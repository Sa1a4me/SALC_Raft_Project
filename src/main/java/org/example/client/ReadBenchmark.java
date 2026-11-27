package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Collections;
import java.util.List;
import java.util.UUID;

/** Small reproducible latency comparison for the two read paths. */
public final class ReadBenchmark {
    private ReadBenchmark() {
    }

    public static Summary run(RaftClient client, RaftPeerId replica, int warmups,
                              int iterations, Path samplesFile, Path summaryFile) throws IOException {
        if (warmups < 0 || iterations < 1) {
            throw new IllegalArgumentException("warmups must be >= 0 and iterations must be >= 1");
        }
        String key = "benchmark-" + UUID.randomUUID();
        String value = "read-benchmark-value";
        String encodedKey = encode(key);
        String encodedValue = encode(value);
        RaftClientReply setup = client.io().send(message("PUT\t" + encodedKey + "\t" + encodedValue));
        requireSuccess(setup);
        ReplicaReadGuard guarded = new ReplicaReadGuard(client, replica);
        guarded.put(key, value);

        for (int i = 0; i < warmups; i++) {
            verify(value, baselineRead(client, encodedKey));
            verify(value, guarded.get(key).value());
        }

        List<Long> baselineLatencies = new ArrayList<>(iterations);
        List<Long> guardedLatencies = new ArrayList<>(iterations);
        long fallbackCount = 0;
        StringBuilder samples = new StringBuilder("mode,iteration,latency_ns,fallback\n");
        for (int i = 1; i <= iterations; i++) {
            long start = System.nanoTime();
            String baselineValue = baselineRead(client, encodedKey);
            long baselineLatency = System.nanoTime() - start;
            verify(value, baselineValue);
            baselineLatencies.add(baselineLatency);
            samples.append("linearizable,").append(i).append(',').append(baselineLatency).append(",false\n");

            start = System.nanoTime();
            ReplicaReadGuard.ReadResult guardedResult = guarded.get(key);
            long guardedLatency = System.nanoTime() - start;
            verify(value, guardedResult.value());
            guardedLatencies.add(guardedLatency);
            if (guardedResult.usedLinearizableFallback()) {
                fallbackCount++;
            }
            samples.append("replica_guard,").append(i).append(',').append(guardedLatency).append(',')
                    .append(guardedResult.usedLinearizableFallback()).append('\n');
        }

        Summary summary = new Summary(summarize(baselineLatencies, 0),
                summarize(guardedLatencies, fallbackCount));
        String summaryCsv = "mode,count,mean_ns,p50_ns,p95_ns,fallbacks,throughput_ops_s\n"
                + summary.baseline().toCsv("linearizable") + "\n"
                + summary.replicaGuard().toCsv("replica_guard") + "\n";
        Files.createDirectories(samplesFile.toAbsolutePath().getParent());
        Files.createDirectories(summaryFile.toAbsolutePath().getParent());
        Files.writeString(samplesFile, samples, StandardCharsets.UTF_8);
        Files.writeString(summaryFile, summaryCsv, StandardCharsets.UTF_8);
        System.out.println("Read benchmark: " + summaryCsv.replace('\n', ' '));
        return summary;
    }

    private static String baselineRead(RaftClient client, String encodedKey) throws IOException {
        RaftClientReply reply = client.io().sendReadOnly(message("GET\t" + encodedKey));
        requireSuccess(reply);
        String response = reply.getMessage().getContent().toStringUtf8();
        if (!response.startsWith("VALUE\t")) {
            throw new IOException("Unexpected benchmark response: " + response);
        }
        return decode(response.substring("VALUE\t".length()));
    }

    private static Metrics summarize(List<Long> values, long fallbacks) {
        List<Long> sorted = new ArrayList<>(values);
        Collections.sort(sorted);
        double mean = values.stream().mapToLong(Long::longValue).average().orElseThrow();
        long p50 = percentile(sorted, 0.50);
        long p95 = percentile(sorted, 0.95);
        return new Metrics(values.size(), mean, p50, p95, fallbacks, 1_000_000_000.0 / mean);
    }

    private static long percentile(List<Long> sorted, double percentile) {
        int index = Math.max(0, (int) Math.ceil(percentile * sorted.size()) - 1);
        return sorted.get(index);
    }

    private static void verify(String expected, String actual) throws IOException {
        if (!expected.equals(actual)) {
            throw new IOException("Read returned a different value: " + actual);
        }
    }

    private static void requireSuccess(RaftClientReply reply) throws IOException {
        if (!reply.isSuccess()) {
            throw new IOException("Raft request failed: " + reply);
        }
    }

    private static Message message(String text) {
        return Message.valueOf(ByteString.copyFromUtf8(text));
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }

    private static String decode(String value) {
        return new String(Base64.getUrlDecoder().decode(value), StandardCharsets.UTF_8);
    }

    public record Metrics(int count, double meanNs, long p50Ns, long p95Ns,
                          long fallbacks, double throughputOpsPerSecond) {
        private String toCsv(String mode) {
            return mode + "," + count + "," + meanNs + "," + p50Ns + "," + p95Ns + ","
                    + fallbacks + "," + throughputOpsPerSecond;
        }
    }

    public record Summary(Metrics baseline, Metrics replicaGuard) {
    }
}
