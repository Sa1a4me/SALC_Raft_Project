package org.example;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.example.client.RaftClientFactory;
import org.example.server.RaftConfig;
import org.example.server.RaftNode;
import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.nio.file.Files;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

/** Short, isolated local smoke test; set RAFT_PEERS to a non-default port range. */
class Stage3LocalClusterTest {
    @Test
    void putGetReplicaVerificationAndLeaderChangeWorkWithOneClient() throws Exception {
        requireSafeTestEnvironment();
        List<RaftNode> nodes = new ArrayList<>();
        try {
            for (int id = 0; id < 3; id++) {
                RaftNode node = new RaftNode(id);
                nodes.add(node);
                node.start();
            }
            try (RaftClient client = RaftClientFactory.create()) {
                awaitLeader(nodes, Duration.ofSeconds(12));
                String key = "stage3-" + UUID.randomUUID();
                String encodedKey = encode(key);
                String encodedValue = encode("local-value");
                RaftClientReply put = client.io().send(message("PUT\t" + encodedKey + "\t" + encodedValue));
                assertTrue(put.isSuccess(), () -> "PUT failed: " + put);
                RaftClientReply get = client.io().sendReadOnly(message("GET\t" + encodedKey));
                assertTrue(get.isSuccess(), () -> "GET failed: " + get);
                assertEquals("VALUE\t" + encodedValue, get.getMessage().getContent().toStringUtf8());

                long minimumIndex = put.getLogIndex();
                for (var peer : RaftConfig.PEERS) {
                    RaftClientReply replicaRead = client.io().sendStaleRead(
                            message("GET\t" + encodedKey), minimumIndex, peer.getId());
                    assertTrue(replicaRead.isSuccess(), () -> "Replica read failed: " + replicaRead);
                    assertEquals("VALUE\t" + encodedValue,
                            replicaRead.getMessage().getContent().toStringUtf8());
                }

                RaftPeerId oldLeader = client.getLeaderId();
                assertNotNull(oldLeader, "Client should know the current leader after a successful request");
                int oldLeaderId = Integer.parseInt(oldLeader.toString().replace("node", ""));
                RaftNode stoppedLeader = nodes.set(oldLeaderId, null);
                stoppedLeader.close();

                RaftClientReply afterElection = client.io().send(
                        message("PUT\t" + encode(key + "-after-election") + "\t" + encodedValue));
                assertTrue(afterElection.isSuccess(), () -> "PUT did not survive leader election: " + afterElection);
                assertNotEquals(oldLeader, client.getLeaderId(),
                        "The same client should discover a different leader after its old leader stops");
            }
        } finally {
            for (int i = nodes.size() - 1; i >= 0; i--) {
                if (nodes.get(i) != null) nodes.get(i).close();
            }
        }
    }

    private static void requireSafeTestEnvironment() {
        String expectedPeers = "node0@127.0.0.1:19870,node1@127.0.0.1:19871,node2@127.0.0.1:19872";
        if (!expectedPeers.equals(System.getenv("RAFT_PEERS"))) {
            throw new IllegalStateException("Stage3LocalClusterTest requires RAFT_PEERS=" + expectedPeers);
        }
        String configuredRoot = System.getenv("RAFT_DATA_ROOT");
        if (configuredRoot == null || configuredRoot.isBlank()) {
            throw new IllegalStateException("Set RAFT_DATA_ROOT to a new directory under the system temp folder.");
        }
        Path root = Path.of(configuredRoot).toAbsolutePath().normalize();
        Path temp = Path.of(System.getProperty("java.io.tmpdir")).toAbsolutePath().normalize();
        Path project = Path.of(System.getProperty("user.dir")).toAbsolutePath().normalize();
        if (!root.startsWith(temp) || root.startsWith(project) || Files.exists(root)
                || root.toString().toLowerCase().startsWith("c:\\raftdata")) {
            throw new IllegalStateException("RAFT_DATA_ROOT must be a new, non-existing directory under " + temp
                    + "; refusing to start nodes with: " + root);
        }
    }
    private static void awaitLeader(List<RaftNode> nodes, Duration timeout) throws Exception {
        long deadline = System.nanoTime() + timeout.toNanos();
        while (System.nanoTime() < deadline) {
            for (RaftNode node : nodes) {
                if (node.isLeaderReady()) return;
            }
            Thread.sleep(100);
        }
        fail("No leader elected within " + timeout);
    }

    private static Message message(String value) {
        return Message.valueOf(ByteString.copyFromUtf8(value));
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }
}