package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.client.RaftClientConfigKeys;
import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.retry.RetryPolicies;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.apache.ratis.util.TimeDuration;
import org.example.server.RaftConfig;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Duration;
import java.time.Instant;
import java.util.Base64;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

/** Independent, frequent read probe used only for client-side leader recovery timing. */
public final class SalcRecoveryProbe {
    private static final long INTERVAL_MS = 100;
    private static final long TIMEOUT_MS = 500;
    private static final Duration KILL_WAIT = Duration.ofMinutes(20);
    private static final Duration RECOVERY_WAIT = Duration.ofMinutes(2);

    private SalcRecoveryProbe() { }

    public static void main(String[] args) throws Exception {
        if (args.length != 1) throw new IllegalArgumentException("Usage: SalcRecoveryProbe <control-directory>");
        Path control = Path.of(args[0]);
        Files.createDirectories(control);
        Path ready = control.resolve("probe-ready.txt");
        Path killAck = control.resolve("kill-ack.txt");
        Path result = control.resolve("probe-result.csv");
        Path done = control.resolve("probe-done.txt");
        if (Files.exists(result) || Files.exists(done)) throw new IllegalStateException("Probe control directory is not fresh.");

        RaftProperties properties = new RaftProperties();
        RaftClientConfigKeys.Rpc.setRequestTimeout(properties,
                TimeDuration.valueOf(TIMEOUT_MS, TimeUnit.MILLISECONDS));
        Message request = Message.valueOf(ByteString.copyFromUtf8("GET\t"
                + Base64.getUrlEncoder().withoutPadding().encodeToString(
                "__salc_recovery_probe__".getBytes(StandardCharsets.UTF_8))));
        AtomicReference<Instant> firstSuccess = new AtomicReference<>();
        AtomicReference<Instant> killTime = new AtomicReference<>();
        ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread thread = new Thread(r, "salc-recovery-probe");
            thread.setDaemon(true);
            return thread;
        });

        try (RaftClient client = RaftClient.newBuilder()
                .setProperties(properties)
                .setRaftGroup(RaftConfig.GROUP)
                .setRetryPolicy(RetryPolicies.retryForeverWithSleep(TimeDuration.valueOf(INTERVAL_MS, TimeUnit.MILLISECONDS)))
                .build()) {
            scheduler.scheduleAtFixedRate(() -> sendProbe(client, request, killTime, firstSuccess),
                    0, INTERVAL_MS, TimeUnit.MILLISECONDS);
            Files.writeString(ready, "interval_ms=" + INTERVAL_MS + " timeout_ms=" + TIMEOUT_MS
                            + " retry_policy=retryForeverWithSleep_100ms started_utc=" + Instant.now() + "\n",
                    StandardCharsets.UTF_8, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);

            Instant waitDeadline = Instant.now().plus(KILL_WAIT);
            while (!Files.exists(killAck) && Instant.now().isBefore(waitDeadline)) Thread.sleep(20);
            if (!Files.exists(killAck)) throw new IllegalStateException("Timed out waiting for leader kill timestamp.");
            Instant killedAt = Instant.parse(Files.readString(killAck).trim());
            killTime.set(killedAt);

            waitDeadline = Instant.now().plus(RECOVERY_WAIT);
            while (firstSuccess.get() == null && Instant.now().isBefore(waitDeadline)) Thread.sleep(20);
            Instant successAt = firstSuccess.get();
            if (successAt == null) throw new IllegalStateException("Probe saw no successful read within " + RECOVERY_WAIT);
            double recoveryMs = Duration.between(killedAt, successAt).toNanos() / 1_000_000.0;
            Files.writeString(result, "kill_timestamp_utc,first_success_utc,recovery_ms,interval_ms,timeout_ms,retry_policy\n"
                            + killedAt + "," + successAt + "," + String.format(java.util.Locale.ROOT, "%.3f", recoveryMs)
                            + "," + INTERVAL_MS + "," + TIMEOUT_MS + ",retryForeverWithSleep_100ms\n",
                    StandardCharsets.UTF_8, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);
            Files.writeString(done, Instant.now().toString(), StandardCharsets.UTF_8,
                    StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);
            System.out.println("Probe recovered at " + successAt + " (" + String.format(java.util.Locale.ROOT,
                    "%.3f", recoveryMs) + " ms after kill)");
        } finally {
            scheduler.shutdownNow();
        }
    }

    private static void sendProbe(RaftClient client, Message request, AtomicReference<Instant> killTime,
                                  AtomicReference<Instant> firstSuccess) {
        try {
            Instant sentAt = Instant.now();
            CompletableFuture<?> requestFuture = client.async().sendReadOnly(request);
            requestFuture.whenComplete((reply, error) -> {
                Instant completedAt = Instant.now();
                Instant killedAt = killTime.get();
                if (error == null && reply instanceof org.apache.ratis.protocol.RaftClientReply result
                        && result.isSuccess() && killedAt != null && !sentAt.isBefore(killedAt)
                        && !completedAt.isBefore(killedAt)) {
                    firstSuccess.compareAndSet(null, completedAt);
                }
            });
        } catch (RuntimeException ignored) {
            // A single failed probe is expected while leadership is changing.
        }
    }
}