package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

/**
 * Safe replica-read experiment: stale reads are fenced by the last acknowledged
 * write index, and fall back to Ratis' linearizable read when the fence is unmet.
 */
public final class ReplicaReadGuard {
    private final RaftClient client;
    private final RaftPeerId replica;
    private long lastWriteIndex;
    private long staleReadSuccesses;
    private long linearizableFallbacks;

    public ReplicaReadGuard(RaftClient client, RaftPeerId replica) {
        this.client = client;
        this.replica = replica;
    }

    public long put(String key, String value) throws IOException {
        RaftClientReply reply = client.io().send(message("PUT\t" + encode(key) + "\t" + encode(value)));
        requireSuccess(reply);
        lastWriteIndex = Math.max(lastWriteIndex, reply.getLogIndex());
        return lastWriteIndex;
    }

    public ReadResult get(String key) throws IOException {
        return getAtMinimumIndex(key, lastWriteIndex);
    }

    /** Exposed for reproducible lag/fallback tests and benchmark scenarios. */
    public ReadResult getAtMinimumIndex(String key, long minIndex) throws IOException {
        Message request = message("GET\t" + encode(key));
        try {
            RaftClientReply staleReply = client.io().sendStaleRead(request, minIndex, replica);
            if (staleReply.isSuccess()) {
                staleReadSuccesses++;
                return new ReadResult(valueOf(staleReply), false, minIndex);
            }
        } catch (IOException ignored) {
            // A stale read that cannot satisfy the index fence uses the safe baseline path.
        }

        linearizableFallbacks++;
        RaftClientReply linearizableReply = client.io().sendReadOnly(request);
        requireSuccess(linearizableReply);
        return new ReadResult(valueOf(linearizableReply), true, minIndex);
    }

    public long getLastWriteIndex() {
        return lastWriteIndex;
    }

    public long getStaleReadSuccesses() {
        return staleReadSuccesses;
    }

    public long getLinearizableFallbacks() {
        return linearizableFallbacks;
    }

    private static String valueOf(RaftClientReply reply) throws IOException {
        String response = reply.getMessage().getContent().toStringUtf8();
        if ("NOT_FOUND".equals(response)) {
            return null;
        }
        if (!response.startsWith("VALUE\t")) {
            throw new IOException("Unexpected key-value response: " + response);
        }
        return decode(response.substring("VALUE\t".length()));
    }

    private static void requireSuccess(RaftClientReply reply) throws IOException {
        if (!reply.isSuccess()) {
            throw new IOException("Raft request failed: " + reply);
        }
    }

    private static Message message(String value) {
        return Message.valueOf(ByteString.copyFromUtf8(value));
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }

    private static String decode(String value) {
        return new String(Base64.getUrlDecoder().decode(value), StandardCharsets.UTF_8);
    }

    public record ReadResult(String value, boolean usedLinearizableFallback, long minIndex) {
    }
}
