package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.example.server.RaftConfig;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.List;
import java.util.Locale;
import java.util.Scanner;
import java.util.UUID;

/** One-shot and interactive client for the replicated key-value demo. */
public final class KeyValueClient {
    private KeyValueClient() { }

    public static void main(String[] args) throws Exception {
        warnAboutLocalhostFallback();
        if (args.length == 1 && "interactive".equalsIgnoreCase(args[0])) {
            runInteractive();
            return;
        }
        if (args.length == 0) {
            printUsage();
            return;
        }
        try (RaftClient client = RaftClientFactory.create()) {
            execute(client, List.of(args));
        } catch (IOException e) {
            reportFailure(e);
            System.exit(1);
        } catch (IllegalArgumentException e) {
            System.err.println(e.getMessage());
            printUsage();
            System.exit(2);
        }
    }

    private static void runInteractive() throws IOException {
        System.out.println("Interactive Raft client. Type help for commands, quit to exit.");
        try (RaftClient client = RaftClientFactory.create(); Scanner input = new Scanner(System.in)) {
            while (true) {
                System.out.print("raft> ");
                if (!input.hasNextLine()) return;
                String line = input.nextLine().trim();
                if (line.isEmpty()) continue;
                try {
                    if (!execute(client, List.of(line.split("\\s+", 3)))) return;
                } catch (IOException e) {
                    reportFailure(e);
                } catch (IllegalArgumentException e) {
                    System.err.println(e.getMessage());
                    printUsage();
                }
            }
        }
    }

    /** Returns false only for quit/exit. */
    private static boolean execute(RaftClient client, List<String> args) throws IOException {
        String operation = args.get(0).toLowerCase(Locale.ROOT);
        switch (operation) {
            case "quit", "exit" -> requireCount(args, 1, "quit");
            case "help" -> {
                requireCount(args, 1, "help");
                printUsage();
            }
            case "status" -> {
                requireCount(args, 1, "status");
                String probe = "__salc_status_probe_" + UUID.randomUUID();
                sendRead(client, probe);
                System.out.println("Leader: " + client.getLeaderId());
            }
            case "put" -> {
                requireCount(args, 3, "put <key> <value>");
                RaftClientReply reply = send(client,
                        "PUT\t" + encode(args.get(1)) + "\t" + encode(args.get(2)));
                System.out.println(reply.getMessage().getContent().toStringUtf8()
                        + " (logIndex=" + reply.getLogIndex() + ")");
            }
            case "get" -> {
                requireCount(args, 2, "get <key>");
                System.out.println(valueFromRead(sendRead(client, args.get(1))));
            }
            case "delete" -> {
                requireCount(args, 2, "delete <key>");
                RaftClientReply reply = send(client, "DELETE\t" + encode(args.get(1)));
                System.out.println(reply.getMessage().getContent().toStringUtf8());
            }
            case "verify" -> verifyEveryPeer(client, args);
            case "interactive" -> throw new IllegalArgumentException(
                    "Start interactive mode with interactive as the only argument.");
            default -> {
                printUsage();
            }
        }
        return !operation.equals("quit") && !operation.equals("exit");
    }

    /** Uses the committed index printed by PUT as the minimum index on every replica. */
    private static void verifyEveryPeer(RaftClient client, List<String> args) throws IOException {
        requireCount(args, 3, "verify <key> <minimum-log-index-from-PUT>");
        final long minimumIndex;
        try {
            minimumIndex = Long.parseLong(args.get(2));
            if (minimumIndex < 0) throw new NumberFormatException("negative index");
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("Use the non-negative logIndex printed by a successful PUT.", e);
        }
        String request = "GET\t" + encode(args.get(1));
        for (var peer : RaftConfig.PEERS) {
            RaftClientReply reply = client.io().sendStaleRead(message(request), minimumIndex, peer.getId());
            requireSuccess(reply);
            // Ratis carries minimumIndex in the stale-read request; reply index is not the applied index.
            System.out.printf("%s requestedMinIndex=%d value=%s%n",
                    peer.getId(), minimumIndex, valueFromRead(reply));
        }
    }

    private static RaftClientReply sendRead(RaftClient client, String key) throws IOException {
        RaftClientReply reply = client.io().sendReadOnly(message("GET\t" + encode(key)));
        requireSuccess(reply);
        return reply;
    }

    private static String valueFromRead(RaftClientReply reply) {
        String response = reply.getMessage().getContent().toStringUtf8();
        return response.startsWith("VALUE\t")
                ? decode(response.substring("VALUE\t".length())) : "NOT_FOUND";
    }

    private static RaftClientReply send(RaftClient client, String command) throws IOException {
        RaftClientReply reply = client.io().send(message(command));
        requireSuccess(reply);
        return reply;
    }

    private static void requireSuccess(RaftClientReply reply) throws IOException {
        if (!reply.isSuccess()) throw new IOException("Raft request was rejected: " + reply);
    }

    private static void requireCount(List<String> args, int expected, String usage) {
        if (args.size() != expected) throw new IllegalArgumentException("Usage: " + usage);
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

    private static void warnAboutLocalhostFallback() {
        String peers = System.getenv("RAFT_PEERS");
        if (peers == null || peers.isBlank()) {
            System.err.println("Warning: RAFT_PEERS is not set; the client will use the default localhost peers.");
        }
    }

    private static void reportFailure(IOException e) {
        System.err.println("Raft request failed. The cluster may be unavailable, lack a quorum, or the request timed out.");
        System.err.println("Peers: " + RaftConfig.PEERS.stream().map(peer -> peer.getAddress()).toList());
        System.err.println("Details: " + e.getMessage());
    }

    private static void printUsage() {
        System.out.println("Usage: KeyValueClient status | put <key> <value> | get <key> | delete <key>");
        System.out.println("       KeyValueClient verify <key> <minimum-log-index-from-PUT>");
        System.out.println("       KeyValueClient interactive");
        System.out.println("Optional client settings: RAFT_CLIENT_REQUEST_TIMEOUT_MS, "
                + "RAFT_CLIENT_RETRY_MAX_ATTEMPTS, RAFT_CLIENT_RETRY_SLEEP_MS");
    }
}