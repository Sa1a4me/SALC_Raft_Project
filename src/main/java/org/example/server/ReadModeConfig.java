package org.example.server;

import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.server.RaftServerConfigKeys;
import org.apache.ratis.util.TimeDuration;

import java.time.Instant;
import java.util.Locale;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.concurrent.TimeUnit;

/** Applies one fixed Ratis read mode before the server starts. */
public final class ReadModeConfig {
    public static final String MODE_ENV = "RAFT_READ_MODE";
    public static final String B2_RATIO_ENV = "RAFT_B2_LEASE_RATIO";
    public static final String B3_RATIO_ENV = "RAFT_B3_LEASE_RATIO";

    private static final DateTimeFormatter TIMESTAMP = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm:ss.SSS XXX");

    private ReadModeConfig() { }

    public static Settings configure(RaftProperties properties) {
        return configure(System.getenv(MODE_ENV), System.getenv(B2_RATIO_ENV),
                System.getenv(B3_RATIO_ENV), properties);
    }

    static Settings configure(String modeText, String b2RatioText, String b3RatioText,
                              RaftProperties properties) {
        String mode = modeText == null || modeText.isBlank()
                ? "DEFAULT" : modeText.trim().toUpperCase(Locale.ROOT);
        switch (mode) {
            case "DEFAULT" -> { /* Preserve the server's existing Ratis defaults. */ }
            case "B1" -> {
                RaftServerConfigKeys.Read.setOption(properties,
                        RaftServerConfigKeys.Read.Option.LINEARIZABLE);
                RaftServerConfigKeys.Read.setLeaderLeaseEnabled(properties, false);
            }
            case "B2" -> setLeaseMode(properties, configuredRatio(b2RatioText, 0.2, B2_RATIO_ENV));
            case "B3" -> setLeaseMode(properties, configuredRatio(b3RatioText,
                    RaftServerConfigKeys.Read.LEADER_LEASE_TIMEOUT_RATIO_DEFAULT, B3_RATIO_ENV));
            default -> throw new IllegalArgumentException(MODE_ENV + " must be B1, B2, or B3; got: " + modeText);
        }
        return new Settings(mode, RaftServerConfigKeys.Read.option(properties),
                RaftServerConfigKeys.Read.leaderLeaseEnabled(properties),
                RaftServerConfigKeys.Read.leaderLeaseTimeoutRatio(properties));
    }

    public static void printEffective(int nodeId, RaftProperties properties, Settings settings) {
        TimeDuration timeoutMin = RaftServerConfigKeys.Rpc.timeoutMin(properties);
        int leaseMs = settings.leaseEnabled()
                ? timeoutMin.multiply(settings.leaseRatio()).toIntExact(TimeUnit.MILLISECONDS) : 0;
        System.out.printf(Locale.ROOT, "[%s] node%d read settings: mode=%s option=%s leaseEnabled=%s "
                        + "leaseRatio=%.3f rpcTimeoutMin=%s leaseMs=%d%n",
                TIMESTAMP.format(Instant.now().atZone(ZoneId.systemDefault())), nodeId, settings.mode(), settings.option(), settings.leaseEnabled(),
                settings.leaseRatio(), timeoutMin, leaseMs);
    }

    private static void setLeaseMode(RaftProperties properties, double ratio) {
        RaftServerConfigKeys.Read.setOption(properties, RaftServerConfigKeys.Read.Option.LINEARIZABLE);
        RaftServerConfigKeys.Read.setLeaderLeaseEnabled(properties, true);
        RaftServerConfigKeys.Read.setLeaderLeaseTimeoutRatio(properties, ratio);
    }

    private static double configuredRatio(String text, double defaultValue, String variable) {
        if (text == null || text.isBlank()) return defaultValue;
        try {
            double ratio = Double.parseDouble(text.trim());
            if (!Double.isFinite(ratio) || ratio <= 0.0 || ratio > 1.0) {
                throw new IllegalArgumentException(variable + " must be greater than 0 and at most 1.");
            }
            return ratio;
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException(variable + " must be a number between 0 and 1.", e);
        }
    }

    record Settings(String mode, RaftServerConfigKeys.Read.Option option,
                    boolean leaseEnabled, double leaseRatio) { }
}