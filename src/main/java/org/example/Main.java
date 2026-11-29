package org.example;

import org.example.server.RaftNode;
import org.example.server.RaftConfig;

public class Main {
    public static void main(String[] args) throws Exception {
        String logLevel = System.getenv("RAFT_LOG_LEVEL");
        if (logLevel == null || logLevel.isBlank()) logLevel = "warn";
        System.setProperty("org.slf4j.simpleLogger.defaultLogLevel", logLevel.trim().toLowerCase());
        final int nodeId;
        try {
            nodeId = parseNodeId(args);
        } catch (IllegalArgumentException e) {
            System.err.println(e.getMessage());
            return;
        }

        RaftNode node = new RaftNode(nodeId);
        Thread shutdownHook = new Thread(() -> closeQuietly(node), "raft-node-shutdown");
        Runtime.getRuntime().addShutdownHook(shutdownHook);
        try {
            node.start();
            System.out.println("Node " + nodeId + " is running...");
            Thread.currentThread().join();
        } finally {
            try {
                Runtime.getRuntime().removeShutdownHook(shutdownHook);
            } catch (IllegalStateException ignored) {
                // The JVM is already shutting down; its hook will close the node.
            }
            node.close();
        }
    }

    static int parseNodeId(String[] args) {
        if (args.length != 1) {
            throw new IllegalArgumentException("Usage: Main <nodeId: 0, 1, or 2>");
        }

        final int nodeId;
        try {
            nodeId = Integer.parseInt(args[0]);
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("nodeId must be 0, 1, or 2.", e);
        }
        if (nodeId < 0 || nodeId >= RaftConfig.PEERS.size()) {
            throw new IllegalArgumentException("nodeId must be 0, 1, or 2.");
        }
        return nodeId;
    }

    private static void closeQuietly(RaftNode node) {
        try {
            node.close();
        } catch (Exception e) {
            System.err.println("Could not close Raft node cleanly: " + e.getMessage());
        }
    }
}
