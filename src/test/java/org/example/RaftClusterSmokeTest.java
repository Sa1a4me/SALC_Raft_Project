package org.example;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.client.RaftClientConfigKeys;
import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.retry.RetryPolicies;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.apache.ratis.util.TimeDuration;
import org.example.client.ReadBenchmark;
import org.example.client.ReplicaReadGuard;
import org.example.server.RaftConfig;
import org.example.server.RaftNode;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.io.TempDir;
import org.junit.jupiter.api.Test;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

class RaftClusterSmokeTest {
    @BeforeAll
    static void requireSafeEnvironment() {
        SafeClusterTestEnvironment.requireSafeClusterEnvironment();
    }

    @Test
    void replicatesGuardedReadsSnapshotsAndRecovery(@TempDir Path testOutputDir) throws Exception {
        String key = "smoke-" + UUID.randomUUID();
        String encodedKey = encode(key);
        String encodedValue = encode("value-21");
        String guardedKey = "guarded-" + UUID.randomUUID();

        withCluster((client, nodes) -> {
            RaftClientReply put = client.io().send(message("PUT\t" + encodedKey + "\t" + encodedValue));
            assertTrue(put.isSuccess(), () -> "PUT failed: " + put);
            RaftClientReply get = client.io().sendReadOnly(message("GET\t" + encodedKey));
            assertTrue(get.isSuccess(), () -> "GET failed: " + get);
            assertEquals("VALUE\t" + encodedValue, get.getMessage().getContent().toStringUtf8());

            ReplicaReadGuard guard = new ReplicaReadGuard(client, RaftConfig.NODE_1.getId());
            long writeIndex = guard.put(guardedKey, "bookmark-value");
            ReplicaReadGuard.ReadResult guardedRead = guard.get(guardedKey);
            assertEquals("bookmark-value", guardedRead.value());
            assertFalse(guardedRead.usedLinearizableFallback());
            assertEquals(writeIndex, guardedRead.minIndex());

            ReplicaReadGuard.ReadResult fallback = guard.getAtMinimumIndex(guardedKey, writeIndex + 10_000);
            assertEquals("bookmark-value", fallback.value());
            assertTrue(fallback.usedLinearizableFallback());
            assertEquals(1, guard.getLinearizableFallbacks());

            ReadBenchmark.run(client, RaftConfig.NODE_1.getId(), 30, 200,
                    testOutputDir.resolve("read-benchmark-samples.csv"),
                    testOutputDir.resolve("read-benchmark-summary.csv"));

            for (RaftNode node : nodes) {
                assertTrue(node.takeSnapshot() > 0, "Snapshot should include an applied log entry");
            }
        });

        // Restart all nodes; snapshots restore the key-value state after shutdown.
        withCluster((client, nodes) -> {
            RaftClientReply recoveredGet = client.io().sendReadOnly(message("GET\t" + encodedKey));
            assertTrue(recoveredGet.isSuccess(), () -> "GET after restart failed: " + recoveredGet);
            assertEquals("VALUE\t" + encodedValue, recoveredGet.getMessage().getContent().toStringUtf8());

            RaftClientReply delete = client.io().send(message("DELETE\t" + encodedKey));
            assertTrue(delete.isSuccess(), () -> "DELETE failed: " + delete);
            RaftClientReply afterDelete = client.io().sendReadOnly(message("GET\t" + encodedKey));
            assertTrue(afterDelete.isSuccess(), () -> "GET after DELETE failed: " + afterDelete);
            assertEquals("NOT_FOUND", afterDelete.getMessage().getContent().toStringUtf8());
        });
    }

    @Test
    void automaticallySnapshotsAndPurgesLogsAfterThreshold() throws Exception {
        String lastKey = "automatic-snapshot-last-" + UUID.randomUUID();
        String encodedLastKey = encode(lastKey);
        String encodedValue = encode("saved-after-compaction");

        withCluster((client, nodes) -> {
            long[] initialSnapshots = new long[nodes.size()];
            for (int nodeId = 0; nodeId < nodes.size(); nodeId++) {
                initialSnapshots[nodeId] = nodes.get(nodeId).getLatestSnapshotIndex();
            }

            for (int i = 0; i < 160; i++) {
                String key = i == 159 ? lastKey : "automatic-snapshot-" + i + "-" + UUID.randomUUID();
                String value = i == 159 ? "saved-after-compaction" : "value-" + i;
                RaftClientReply write = client.io().send(message(
                        "PUT\t" + encode(key) + "\t" + encode(value)));
                assertTrue(write.isSuccess(), "Write " + i + " failed: " + write);
            }

            long deadline = System.nanoTime() + Duration.ofSeconds(30).toNanos();
            boolean compacted = false;
            while (System.nanoTime() < deadline) {
                compacted = true;
                for (int nodeId = 0; nodeId < nodes.size(); nodeId++) {
                    compacted &= nodes.get(nodeId).getLatestSnapshotIndex() > initialSnapshots[nodeId];
                    compacted &= nodes.get(nodeId).getLogStartIndex() > 0;
                }
                if (compacted) {
                    break;
                }
                Thread.sleep(100);
            }
            assertTrue(compacted, "Each replica should create a new snapshot and purge old log entries");

            RaftClientReply read = client.io().sendReadOnly(message("GET\t" + encodedLastKey));
            assertTrue(read.isSuccess(), () -> "GET after automatic compaction failed: " + read);
            assertEquals("VALUE\t" + encodedValue, read.getMessage().getContent().toStringUtf8());
        });
    }
    @Test
    void failsOverAfterLeaderStopAndRejectsWriteWithoutQuorum() throws Exception {
        String key = "failure-test-" + UUID.randomUUID();
        String encodedKey = encode(key);
        String encodedValue = encode("committed-before-failure");
        String encodedAfterFailover = encode("committed-after-failover");
        String unavailableKey = encode("must-not-commit-" + UUID.randomUUID());
        String recoveredKey = encode("recovered-after-quorum-" + UUID.randomUUID());
        List<Integer> stoppedFollowers = new ArrayList<>();

        withCluster((client, nodes) -> {
            int originalLeaderId = awaitLeader(nodes, Set.of(), Duration.ofSeconds(20));
            RaftClientReply beforeFailure = client.io().send(
                    message("PUT\t" + encodedKey + "\t" + encodedValue));
            assertTrue(beforeFailure.isSuccess(), () -> "Initial PUT failed: " + beforeFailure);

            RaftNode stoppedLeader = nodes.set(originalLeaderId, null);
            stoppedLeader.close();
            int newLeaderId = awaitLeader(nodes, Set.of(originalLeaderId), Duration.ofSeconds(20));
            assertNotEquals(originalLeaderId, newLeaderId, "The cluster should elect a different leader");

            RaftClientReply afterFailover = client.io().send(
                    message("PUT\t" + encodedKey + "\t" + encodedAfterFailover));
            assertTrue(afterFailover.isSuccess(), () -> "PUT after leader failover failed: " + afterFailover);
            RaftClientReply failoverRead = client.io().sendReadOnly(message("GET\t" + encodedKey));
            assertTrue(failoverRead.isSuccess(), () -> "GET after leader failover failed: " + failoverRead);
            assertEquals("VALUE\t" + encodedAfterFailover,
                    failoverRead.getMessage().getContent().toStringUtf8());

            RaftNode returnedLeader = new RaftNode(originalLeaderId);
            nodes.set(originalLeaderId, returnedLeader);
            returnedLeader.start();
            awaitLeader(nodes, Set.of(), Duration.ofSeconds(20));
            RaftClientReply rejoinedRead = client.io().sendReadOnly(message("GET\t" + encodedKey));
            assertTrue(rejoinedRead.isSuccess(), () -> "GET after node rejoin failed: " + rejoinedRead);
            assertEquals("VALUE\t" + encodedAfterFailover,
                    rejoinedRead.getMessage().getContent().toStringUtf8());

            int survivingLeaderId = awaitLeader(nodes, Set.of(), Duration.ofSeconds(20));
            for (int id = 0; id < nodes.size(); id++) {
                if (id != survivingLeaderId) {
                    RaftNode follower = nodes.set(id, null);
                    follower.close();
                    stoppedFollowers.add(id);
                }
            }

            try (RaftClient boundedClient = newNoRetryClient()) {
                boolean writeRejected;
                try {
                    RaftClientReply noQuorumReply = boundedClient.io().send(
                            message("PUT\t" + unavailableKey + "\t" + encodedValue));
                    writeRejected = !noQuorumReply.isSuccess();
                } catch (IOException expectedWithoutQuorum) {
                    writeRejected = true;
                }
                assertTrue(writeRejected, "A single node must not acknowledge a write without a majority");
            }

            for (int id : stoppedFollowers) {
                RaftNode returnedFollower = new RaftNode(id);
                nodes.set(id, returnedFollower);
                returnedFollower.start();
            }
            stoppedFollowers.clear();

            awaitLeader(nodes, Set.of(), Duration.ofSeconds(20));
            RaftClientReply recoveredWrite = client.io().send(
                    message("PUT\t" + recoveredKey + "\t" + encodedValue));
            assertTrue(recoveredWrite.isSuccess(), () -> "PUT after quorum restoration failed: " + recoveredWrite);
            RaftClientReply recoveredRead = client.io().sendReadOnly(message("GET\t" + recoveredKey));
            assertTrue(recoveredRead.isSuccess(), () -> "GET after quorum restoration failed: " + recoveredRead);
            assertEquals("VALUE\t" + encodedValue, recoveredRead.getMessage().getContent().toStringUtf8());
        });
    }

    private static int awaitLeader(List<RaftNode> nodes, Set<Integer> excluded, Duration timeout)
            throws Exception {
        long deadline = System.nanoTime() + timeout.toNanos();
        while (System.nanoTime() < deadline) {
            for (int id = 0; id < nodes.size(); id++) {
                RaftNode node = nodes.get(id);
                if (node != null && !excluded.contains(id) && node.isLeaderReady()) {
                    return id;
                }
            }
            Thread.sleep(100);
        }
        fail("No ready leader elected within " + timeout);
        return -1;
    }

    private static RaftClient newNoRetryClient() {
        RaftProperties properties = new RaftProperties();
        RaftClientConfigKeys.Rpc.setRequestTimeout(properties, TimeDuration.valueOf(2, TimeUnit.SECONDS));
        return RaftClient.newBuilder()
                .setProperties(properties)
                .setRaftGroup(RaftConfig.GROUP)
                .setRetryPolicy(RetryPolicies.noRetry())
                .build();
    }

    private static void withCluster(ClusterAction action) throws Exception {
        List<RaftNode> nodes = new ArrayList<>();
        try {
            for (int id = 0; id < 3; id++) {
                RaftNode node = new RaftNode(id);
                nodes.add(node);
                node.start();
            }
            try (RaftClient client = RaftClient.newBuilder()
                    .setProperties(new RaftProperties())
                    .setRaftGroup(RaftConfig.GROUP)
                    .build()) {
                action.run(client, nodes);
            }
        } finally {
            for (int i = nodes.size() - 1; i >= 0; i--) {
                RaftNode node = nodes.get(i);
                if (node != null) {
                    node.close();
                }
            }
        }
    }

    @FunctionalInterface
    private interface ClusterAction {
        void run(RaftClient client, List<RaftNode> nodes) throws Exception;
    }

    private static Message message(String text) {
        return Message.valueOf(ByteString.copyFromUtf8(text));
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }
}

