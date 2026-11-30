package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.protocol.RaftPeer;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.example.server.RaftConfig;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Base64;
import java.util.List;
import java.util.Locale;
import java.util.UUID;

/** Small correctness check for index-fenced replica reads on a running cluster. */
public final class SalcStaleReadCheck {
    private static final String EXPECTED_PEERS = "node0@node0:19870,node1@node1:19871,node2@node2:19872";

    private SalcStaleReadCheck() { }

    public static void main(String[] args) throws Exception {
        if (args.length != 0) throw new IllegalArgumentException("This check takes no arguments.");
        String mode = System.getenv("RAFT_READ_MODE");
        if (!List.of("B1", "B2", "B3").contains(mode)) {
            throw new IllegalStateException("RAFT_READ_MODE must be B1, B2, or B3.");
        }
        String peers = System.getenv("RAFT_PEERS");
        if (!EXPECTED_PEERS.equals(peers)) {
            throw new IllegalStateException("This isolated check requires RAFT_PEERS=" + EXPECTED_PEERS);
        }

        String key = "stale-check-" + UUID.randomUUID();
        String value = "value-" + UUID.randomUUID();
        Message put = message("PUT\t" + encode(key) + "\t" + encode(value));
        Message get = message("GET\t" + encode(key));
        long committedIndex;
        try (RaftClient client = RaftClientFactory.create()) {
            RaftClientReply write = client.io().send(put);
            requireSuccess(write, "PUT");
            committedIndex = write.getLogIndex();

            for (RaftPeer peer : RaftConfig.PEERS) {
                verifyCommittedFence(client, peer, get, value, committedIndex);
                verifyFutureFenceIsRejected(client, peer, get, committedIndex + 1_000_000);
            }
        }
        System.out.printf(Locale.ROOT,
                "STALE_READ_CHECK_OK mode=%s committedIndex=%d replicas=%d futureFenceRejected=true%n",
                mode, committedIndex, RaftConfig.PEERS.size());
    }

    private static void verifyCommittedFence(RaftClient client, RaftPeer peer, Message get,
                                             String expectedValue, long minIndex) throws Exception {
        long deadline = System.nanoTime() + Duration.ofSeconds(10).toNanos();
        IOException lastError = null;
        while (System.nanoTime() < deadline) {
            try {
                RaftClientReply reply = client.io().sendStaleRead(get, minIndex, peer.getId());
                if (reply.isSuccess()) {
                    String expected = "VALUE\t" + encode(expectedValue);
                    String actual = reply.getMessage().getContent().toStringUtf8();
                    if (!expected.equals(actual)) {
                        throw new IllegalStateException("Wrong value from " + peer.getId() + ": " + actual);
                    }
                    return;
                }
                lastError = new IOException("Stale read has not reached minIndex on " + peer.getId() + ": " + reply);
            } catch (IOException e) {
                lastError = e;
            }
            Thread.sleep(100);
        }
        throw new IOException("Replica did not serve the committed value at minIndex: " + peer.getId(), lastError);
    }

    private static void verifyFutureFenceIsRejected(RaftClient client, RaftPeer peer,
                                                     Message get, long impossibleIndex) throws IOException {
        try {
            RaftClientReply reply = client.io().sendStaleRead(get, impossibleIndex, peer.getId());
            if (reply.isSuccess()) {
                throw new IOException("Replica " + peer.getId() + " incorrectly served a future minIndex="
                        + impossibleIndex);
            }
        } catch (IOException expected) {
            if (expected.getMessage() != null && expected.getMessage().startsWith("Replica ")) throw expected;
            // An unmet index fence may be reported either as a failed reply or as an I/O error.
        }
    }

    private static void requireSuccess(RaftClientReply reply, String operation) throws IOException {
        if (!reply.isSuccess()) throw new IOException(operation + " failed: " + reply);
    }

    private static Message message(String text) {
        return Message.valueOf(ByteString.copyFromUtf8(text));
    }

    private static String encode(String text) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(text.getBytes(StandardCharsets.UTF_8));
    }
}
