package org.example.server;

import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.server.RaftServer;

import java.io.IOException;
import java.time.Instant;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.Locale;
import java.util.Objects;

/** Polls Ratis' public division information and prints observed leader changes. */
final class LeaderChangeLogger implements AutoCloseable {
    private static final long POLL_INTERVAL_MS = 100;
    private static final DateTimeFormatter TIMESTAMP = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm:ss.SSS XXX");
    private final RaftServer server;
    private final int nodeId;
    private volatile boolean running;
    private Thread thread;

    LeaderChangeLogger(RaftServer server, int nodeId) {
        this.server = server;
        this.nodeId = nodeId;
    }

    void start() {
        running = true;
        thread = new Thread(this::watch, "leader-change-node-" + nodeId);
        thread.setDaemon(true);
        thread.start();
    }

    private void watch() {
        RaftPeerId previousLeader = null;
        boolean firstObservation = true;
        while (running) {
            try {
                var info = server.getDivision(RaftConfig.GROUP_ID).getInfo();
                RaftPeerId leader = info.getLeaderId();
                if (firstObservation || !Objects.equals(previousLeader, leader)) {
                    System.out.printf(Locale.ROOT, "[%s] node%d observed leader change: %s (term=%d)%n",
                            TIMESTAMP.format(Instant.now().atZone(ZoneId.systemDefault())), nodeId, leader == null ? "unknown" : leader,
                            info.getCurrentTerm());
                    previousLeader = leader;
                    firstObservation = false;
                }
                Thread.sleep(POLL_INTERVAL_MS);
            } catch (IOException e) {
                if (running) {
                    System.err.printf(Locale.ROOT, "[%s] node%d could not inspect leader: %s%n",
                            TIMESTAMP.format(Instant.now().atZone(ZoneId.systemDefault())), nodeId, e.getMessage());
                }
                return;
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
        }
    }

    @Override
    public void close() {
        running = false;
        if (thread != null) thread.interrupt();
    }
}