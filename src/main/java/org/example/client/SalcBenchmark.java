package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.client.RaftClientConfigKeys;
import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.apache.ratis.retry.RetryPolicies;
import org.apache.ratis.util.TimeDuration;
import org.example.server.RaftConfig;

import java.io.BufferedWriter;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;
import java.util.Random;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

/** Short reproducible workload runner; network faults are applied outside the client. */
public final class SalcBenchmark {
    private static final String EXPECTED_PEERS =
            "node0@node0:19870,node1@node1:19871,node2@node2:19872";
    private static final long SEED = 416_2026L;
    private static final int KEY_COUNT = 16;

    private SalcBenchmark() { }

    public static void main(String[] args) throws Exception {
        if (args.length != 7) {
            throw new IllegalArgumentException("Usage: <B1|B2|B3> <90-10|50-50> "
                    + "<normal|delay10|delay20|delay25|delay50|delay100|jitter|loss|leader-kill> "
                    + "<run> <warmup-count> <sample-count> <control-dir>");
        }
        String mode = args[0].toUpperCase(Locale.ROOT);
        String workload = args[1];
        String condition = args[2];
        int run = positiveInt(args[3], "run");
        int warmupCount = nonNegativeInt(args[4], "warmup-count");
        int sampleCount = positiveInt(args[5], "sample-count");
        if (!List.of("B1", "B2", "B3").contains(mode)) throw new IllegalArgumentException("Mode must be B1, B2, or B3.");
        if (!List.of("90-10", "50-50").contains(workload)) throw new IllegalArgumentException("Workload must be 90-10 or 50-50.");
        if (!List.of("normal", "delay10", "delay20", "delay25", "delay50", "delay100", "jitter", "loss", "leader-kill").contains(condition)) {
            throw new IllegalArgumentException("Unknown condition: " + condition);
        }
        if ("leader-kill".equals(condition) && sampleCount < 4) {
            throw new IllegalArgumentException("leader-kill smoke run needs at least four measured samples.");
        }
        checkPeerConfiguration();
        if (!mode.equalsIgnoreCase(System.getenv("RAFT_READ_MODE"))) {
            throw new IllegalStateException("Client mode and node RAFT_READ_MODE must match.");
        }

        Path output = Path.of(System.getProperty("salc.outputDir", "results/salc")).toAbsolutePath().normalize();
        Files.createDirectories(output);
        Path control = Path.of(args[6]).toAbsolutePath().normalize();
        Files.createDirectories(control);
        String id = UUID.randomUUID().toString();
        String stem = String.format(Locale.ROOT, "salc_%s_%s_%s_run%02d_%s", mode, workload,
                condition, run, id.substring(0, 8));
        Path rawPath = output.resolve(stem + "_samples.csv");
        Path summaryPath = output.resolve(stem + "_summary.csv");
        Random random = new Random(SEED + mode.hashCode() + workload.hashCode() + run);
        double getRatio = "90-10".equals(workload) ? 0.90 : 0.50;
        String prefix = "stage4-" + id + "-";
        List<Double> getLatenciesMs = new ArrayList<>();
        long errors = 0;
        long successes = 0;
        Instant killAt = null;
        Double recoveryMs = null;
        int killedNode = -1;
        String persistedKey = prefix + "key-0";
        String persistedValue = "seed-" + id;
        long persistedIndex = -1;
        String persistenceCheck = "not_run";
        String persistenceCheckReason = "";

        try (RaftClient client = RaftClientFactory.create();
             BufferedWriter raw = Files.newBufferedWriter(rawPath, StandardCharsets.UTF_8,
                     StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE)) {
            raw.write("mode,workload,condition,run,sequence,operation,start_utc,end_utc,latency_ms,success,value,main_workload_first_success_after_kill_ms\n");
            for (int i = 0; i < KEY_COUNT; i++) {
                String key = prefix + "key-" + i;
                String value = i == 0 ? persistedValue : "seed-" + id + "-" + i;
                RaftClientReply reply = put(client, key, value);
                persistedKey = key;
                persistedValue = value;
                persistedIndex = reply.getLogIndex();
            }
            awaitLeader(client, Duration.ofSeconds(12));
            for (int i = 0; i < warmupCount; i++) {
                executeOperation(client, random, getRatio, prefix, i, null);
            }

            long measureStarted = System.nanoTime();
            for (int sequence = 0; sequence < sampleCount; sequence++) {
                if ("leader-kill".equals(condition) && sequence == sampleCount / 2) {
                    RaftPeerId leader = client.getLeaderId();
                    if (leader == null) throw new IOException("Client has no known leader to stop.");
                    killedNode = nodeId(leader);
                    killAt = requestKillAndWait(control, killedNode);
                }

                boolean get = random.nextDouble() < getRatio;
                String key = prefix + "key-" + (1 + random.nextInt(KEY_COUNT - 1));
                String value = "v-" + run + "-" + sequence + "-" + UUID.randomUUID();
                Instant startedAt = Instant.now();
                long startedNanos = System.nanoTime();
                boolean success;
                String response = "";
                try {
                    if (get) {
                        response = read(client, key);
                    } else {
                        RaftClientReply write = put(client, key, value);
                        response = write.getMessage().getContent().toStringUtf8();
                        persistedKey = key;
                        persistedValue = value;
                        persistedIndex = write.getLogIndex();
                    }
                    success = true;
                    successes++;
                } catch (IOException e) {
                    success = false;
                    errors++;
                    response = e.getClass().getSimpleName() + ":" + oneLine(e.getMessage());
                }
                Instant endedAt = Instant.now();
                double latencyMs = (System.nanoTime() - startedNanos) / 1_000_000.0;
                if (success && get) getLatenciesMs.add(latencyMs);
                String rowRecovery = "";
                if (success && killAt != null && recoveryMs == null) {
                    recoveryMs = (double) Duration.between(killAt, endedAt).toNanos() / 1_000_000.0;
                    rowRecovery = String.format(Locale.ROOT, "%.3f", recoveryMs);
                }
                writeCsvRow(raw, mode, workload, condition, run, sequence + 1,
                        get ? "GET" : "PUT", startedAt, endedAt, latencyMs, success, response, rowRecovery);
            }
            long measureNanos = System.nanoTime() - measureStarted;
            if (killAt != null) {
                if (recoveryMs == null) throw new IOException("No successful request followed the leader kill.");
                try {
                    restartAndVerify(control, killedNode, persistedKey, persistedValue, persistedIndex);
                    persistenceCheck = "passed";
                } catch (Exception e) {
                    persistenceCheck = "failed";
                    persistenceCheckReason = oneLine(e.getClass().getSimpleName() + ": " + e.getMessage());
                }
            }
            writeSummary(summaryPath, mode, workload, condition, run, getLatenciesMs,
                    successes, errors, measureNanos, killAt, recoveryMs, persistenceCheck, persistenceCheckReason);
            System.out.printf(Locale.ROOT, "Samples: %s%nSummary: %s%nPersistence check: %s%s%nGET mean/p50/p95: %.3f/%.3f/%.3f ms; "
                            + "throughput=%.2f req/s; errors=%d; main_workload_first_success_after_kill_ms=%s%n",
                    rawPath, summaryPath, persistenceCheck,
                    persistenceCheckReason.isBlank() ? "" : " (" + persistenceCheckReason + ")",
                    mean(getLatenciesMs), percentile(getLatenciesMs, 0.50),
                    percentile(getLatenciesMs, 0.95), successes / (measureNanos / 1_000_000_000.0), errors,
                    recoveryMs == null ? "not measured" : String.format(Locale.ROOT, "%.3f", recoveryMs));
        }
    }

    private static void checkPeerConfiguration() {
        String peers = System.getenv("RAFT_PEERS");
        if (!EXPECTED_PEERS.equals(peers)) {
            throw new IllegalStateException("Benchmark requires the isolated 19870-19872 Docker peer map: "
                    + EXPECTED_PEERS + "; got " + peers);
        }
    }

    private static Instant requestKillAndWait(Path control, int nodeId) throws Exception {
        Path request = control.resolve("kill-request.txt");
        Path acknowledgement = control.resolve("kill-ack.txt");
        Files.writeString(request, Integer.toString(nodeId), StandardCharsets.UTF_8,
                StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);
        return waitForTimestamp(acknowledgement, Duration.ofSeconds(30));
    }

    private static void restartAndVerify(Path control, int nodeId,
                                         String key, String value, long index) throws Exception {
        Path request = control.resolve("restart-request.txt");
        Path acknowledgement = control.resolve("restart-ack.txt");
        String record = nodeId + "\n" + index + "\n" + encode(key) + "\n" + encode(value) + "\n";
        Files.writeString(request, record, StandardCharsets.UTF_8,
                StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);
        waitForTimestamp(acknowledgement, Duration.ofSeconds(30));
        long deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos();
        IOException lastError = null;
        while (System.nanoTime() < deadline) {
            // Each attempt gets its own client so a failed transport/executor
            // cannot be reused by the next retry.
            try (RaftClient verificationClient = createPersistenceCheckClient()) {
                try {
                    RaftClientReply reply = verificationClient.io().sendStaleRead(
                            message("GET\t" + encode(key)), index,
                            RaftPeerId.valueOf("node" + nodeId));
                    requireSuccess(reply);
                    if (!("VALUE\t" + encode(value)).equals(reply.getMessage().getContent().toStringUtf8())) {
                        throw new IOException("Restarted replica returned a different value.");
                    }
                    return;
                } catch (Exception e) {
                    lastError = e instanceof IOException io ? io : new IOException(e);
                }
            } catch (Exception e) {
                lastError = e instanceof IOException io ? io : new IOException(e);
            }
            Thread.sleep(250);
        }
        throw new IOException("Restarted node did not rejoin with persisted data within 20 seconds.", lastError);
    }

    private static RaftClient createPersistenceCheckClient() {
        RaftProperties properties = new RaftProperties();
        RaftClientConfigKeys.Rpc.setRequestTimeout(properties, TimeDuration.valueOf(1, TimeUnit.SECONDS));
        return RaftClient.newBuilder().setProperties(properties).setRaftGroup(RaftConfig.GROUP)
                .setRetryPolicy(RetryPolicies.retryUpToMaximumCountWithFixedSleep(
                        1, TimeDuration.valueOf(100, TimeUnit.MILLISECONDS)))
                .build();
    }

    private static Instant waitForTimestamp(Path file, Duration timeout) throws Exception {
        long deadline = System.nanoTime() + timeout.toNanos();
        while (System.nanoTime() < deadline) {
            if (Files.exists(file)) return Instant.parse(Files.readString(file).trim());
            Thread.sleep(50);
        }
        throw new IOException("Timed out waiting for experiment controller file: " + file.getFileName());
    }

    private static void awaitLeader(RaftClient client, Duration timeout) throws Exception {
        long deadline = System.nanoTime() + timeout.toNanos();
        while (System.nanoTime() < deadline) {
            if (client.getLeaderId() != null) return;
            try { client.io().sendReadOnly(message("GET\t" + encode("__salc_probe__"))); }
            catch (IOException ignored) { /* Try again while the test cluster elects a leader. */ }
            Thread.sleep(100);
        }
        throw new IOException("No leader became available within " + timeout);
    }

    private static int nodeId(RaftPeerId peerId) {
        String value = peerId.toString();
        if (!value.matches("node[0-2]")) throw new IllegalArgumentException("Unexpected leader id: " + value);
        return Integer.parseInt(value.substring("node".length()));
    }

    private static String read(RaftClient client, String key) throws IOException {
        RaftClientReply reply = client.io().sendReadOnly(message("GET\t" + encode(key)));
        requireSuccess(reply);
        String response = reply.getMessage().getContent().toStringUtf8();
        return response.startsWith("VALUE\t") ? decode(response.substring(6)) : "NOT_FOUND";
    }

    private static RaftClientReply put(RaftClient client, String key, String value) throws IOException {
        RaftClientReply reply = client.io().send(message("PUT\t" + encode(key) + "\t" + encode(value)));
        requireSuccess(reply);
        return reply;
    }

    private static void executeOperation(RaftClient client, Random random, double getRatio,
                                         String prefix, int sequence, String ignored) throws IOException {
        String key = prefix + "key-" + (1 + random.nextInt(KEY_COUNT - 1));
        if (random.nextDouble() < getRatio) {
            read(client, key);
        } else {
            put(client, key, "warmup-" + sequence);
        }
    }

    private static Message message(String text) {
        return Message.valueOf(ByteString.copyFromUtf8(text));
    }

    private static void requireSuccess(RaftClientReply reply) throws IOException {
        if (!reply.isSuccess()) throw new IOException("Raft request rejected: " + reply);
    }

    private static int positiveInt(String text, String name) {
        int value = nonNegativeInt(text, name);
        if (value == 0) throw new IllegalArgumentException(name + " must be greater than zero.");
        return value;
    }

    private static int nonNegativeInt(String text, String name) {
        try {
            int value = Integer.parseInt(text);
            if (value < 0) throw new NumberFormatException("negative");
            return value;
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException(name + " must be a non-negative integer.", e);
        }
    }

    private static void writeCsvRow(BufferedWriter writer, String mode, String workload, String condition,
                                    int run, int sequence, String operation, Instant start, Instant end,
                                    double latencyMs, boolean success, String value, String recoveryMs) throws IOException {
        writer.write(String.join(",", csv(mode), csv(workload), csv(condition), Integer.toString(run),
                Integer.toString(sequence), operation, start.toString(), end.toString(),
                String.format(Locale.ROOT, "%.3f", latencyMs), Boolean.toString(success), csv(value), recoveryMs));
        writer.newLine();
        writer.flush();
    }

    private static void writeSummary(Path path, String mode, String workload, String condition, int run,
                                    List<Double> getLatencies, long successes, long errors, long elapsedNanos,
                                    Instant killAt, Double recoveryMs, String persistenceCheck,
                                    String persistenceCheckReason) throws IOException {
        try (BufferedWriter writer = Files.newBufferedWriter(path, StandardCharsets.UTF_8,
                StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE)) {
            writer.write("mode,workload,condition,run,seed,get_successes,error_count,throughput_req_s,"
                    + "get_mean_ms,get_p50_ms,get_p95_ms,kill_timestamp_utc,main_workload_first_success_after_kill_ms,lease_read_ratio,persistence_check,persistence_check_reason\n");
            writer.write(String.join(",", mode, workload, condition, Integer.toString(run), Long.toString(SEED),
                    Long.toString(getLatencies.size()), Long.toString(errors),
                    String.format(Locale.ROOT, "%.3f", successes / (elapsedNanos / 1_000_000_000.0)),
                    metric(mean(getLatencies)), metric(percentile(getLatencies, 0.50)),
                    metric(percentile(getLatencies, 0.95)), killAt == null ? "" : killAt.toString(),
                    recoveryMs == null ? "" : String.format(Locale.ROOT, "%.3f", recoveryMs), "not-observable",
                    persistenceCheck, csv(persistenceCheckReason)));
            writer.newLine();
        }
    }

    private static double mean(List<Double> values) {
        return values.stream().mapToDouble(Double::doubleValue).average().orElse(Double.NaN);
    }

    private static double percentile(List<Double> values, double percentile) {
        if (values.isEmpty()) return Double.NaN;
        List<Double> sorted = values.stream().sorted(Comparator.naturalOrder()).toList();
        int index = Math.max(0, (int) Math.ceil(percentile * sorted.size()) - 1);
        return sorted.get(index);
    }

    private static String metric(double value) {
        return Double.isFinite(value) ? String.format(Locale.ROOT, "%.3f", value) : "";
    }

    private static String csv(String value) {
        String safe = value == null ? "" : value;
        return "\"" + safe.replace("\"", "\"\"") + "\"";
    }

    private static String oneLine(String value) {
        return value == null ? "" : value.replace('\n', ' ').replace('\r', ' ');
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }

    private static String decode(String value) {
        return new String(Base64.getUrlDecoder().decode(value), StandardCharsets.UTF_8);
    }
}
