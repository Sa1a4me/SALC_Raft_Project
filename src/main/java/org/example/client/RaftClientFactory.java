package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.client.RaftClientConfigKeys;
import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.retry.RetryPolicies;
import org.apache.ratis.util.TimeDuration;
import org.example.server.RaftConfig;

import java.util.concurrent.TimeUnit;

/** Builds CLI clients with bounded, environment-configurable retries. */
public final class RaftClientFactory {
    private static final int DEFAULT_TIMEOUT_MS = 5_000;
    private static final int DEFAULT_MAX_ATTEMPTS = 8;
    private static final int DEFAULT_RETRY_SLEEP_MS = 500;

    private RaftClientFactory() {
    }

    public static RaftClient create() {
        int timeoutMs = positiveInt("RAFT_CLIENT_REQUEST_TIMEOUT_MS", DEFAULT_TIMEOUT_MS);
        int maxAttempts = positiveInt("RAFT_CLIENT_RETRY_MAX_ATTEMPTS", DEFAULT_MAX_ATTEMPTS);
        int retrySleepMs = positiveInt("RAFT_CLIENT_RETRY_SLEEP_MS", DEFAULT_RETRY_SLEEP_MS);

        RaftProperties properties = new RaftProperties();
        RaftClientConfigKeys.Rpc.setRequestTimeout(properties,
                TimeDuration.valueOf(timeoutMs, TimeUnit.MILLISECONDS));

        return RaftClient.newBuilder()
                .setProperties(properties)
                .setRaftGroup(RaftConfig.GROUP)
                .setRetryPolicy(RetryPolicies.retryUpToMaximumCountWithFixedSleep(
                        maxAttempts, TimeDuration.valueOf(retrySleepMs, TimeUnit.MILLISECONDS)))
                .build();
    }

    private static int positiveInt(String variable, int defaultValue) {
        String configured = System.getenv(variable);
        if (configured == null || configured.isBlank()) {
            return defaultValue;
        }
        try {
            int value = Integer.parseInt(configured.trim());
            if (value <= 0) {
                throw new IllegalArgumentException(variable + " must be greater than zero.");
            }
            return value;
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException(variable + " must be a positive integer.", e);
        }
    }
}
