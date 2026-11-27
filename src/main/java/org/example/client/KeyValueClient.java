package org.example.client;

import org.apache.ratis.client.RaftClient;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftClientReply;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.example.server.RaftConfig;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.UUID;

/** Command-line client for the replicated key-value demo. */
public final class KeyValueClient {
    private KeyValueClient() {
    }

    public static void main(String[] args) throws Exception {
        if (args.length == 1 && "status".equalsIgnoreCase(args[0])) {
            showStatus();
            return;
        }
        if (args.length < 2) {
            printUsage();
            return;
        }

        final String operation = args[0].toLowerCase();
        final String key = args[1];
        try (RaftClient client = RaftClientFactory.create()) {
            switch (operation) {
                case "put" -> {
                    if (args.length != 3) {
                        printUsage();
                        return;
                    }
                    final String command = "PUT\t" + encode(key) + "\t" + encode(args[2]);
                    System.out.println(send(client, command));
                }
                case "get" -> {
                    if (args.length != 2) {
                        printUsage();
                        return;
                    }
                    final RaftClientReply reply = client.io().sendReadOnly(message("GET\t" + encode(key)));
                    requireSuccess(reply);
                    final String response = reply.getMessage().getContent().toStringUtf8();
                    if (response.startsWith("VALUE\t")) {
                        System.out.println(decode(response.substring("VALUE\t".length())));
                    } else {
                        System.out.println("NOT_FOUND");
                    }
                }
                case "delete" -> {
                    if (args.length != 2) {
                        printUsage();
                        return;
                    }
                    System.out.println(send(client, "DELETE\t" + encode(key)));
                }
                default -> printUsage();
            }
        } catch (IOException e) {
            System.err.println("Raft request failed. The cluster may be unavailable, lack a quorum, "
                    + "or the request timed out.");
            System.err.println("Peers: " + RaftConfig.PEERS.stream().map(peer -> peer.getAddress()).toList());
            System.err.println("Details: " + e.getMessage());
            System.exit(1);
        }
    }

    /** A read-only probe lets Ratis update the client's known leader before reporting it. */
    private static void showStatus() throws Exception {
        try (RaftClient client = RaftClientFactory.create()) {
            String probeKey = "__salc_status_probe_" + UUID.randomUUID();
            RaftClientReply reply = client.io().sendReadOnly(message("GET\t" + encode(probeKey)));
            requireSuccess(reply);
            System.out.println("Leader: " + client.getLeaderId());
        } catch (IOException e) {
            System.err.println("Cannot get cluster status. The cluster may be unavailable, lack a quorum, "
                    + "or the request timed out.");
            System.err.println("Peers: " + RaftConfig.PEERS.stream().map(peer -> peer.getAddress()).toList());
            System.err.println("Details: " + e.getMessage());
            System.exit(1);
        }
    }

    private static String send(RaftClient client, String command) throws IOException {
        final RaftClientReply reply = client.io().send(message(command));
        requireSuccess(reply);
        return reply.getMessage().getContent().toStringUtf8();
    }

    private static void requireSuccess(RaftClientReply reply) throws IOException {
        if (!reply.isSuccess()) {
            throw new IOException("Raft request was rejected: " + reply);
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

    private static void printUsage() {
        System.out.println("Usage: KeyValueClient status | put <key> <value> | get <key> | delete <key>");
        System.out.println("Optional client settings: RAFT_CLIENT_REQUEST_TIMEOUT_MS, "
                + "RAFT_CLIENT_RETRY_MAX_ATTEMPTS, RAFT_CLIENT_RETRY_SLEEP_MS");
    }
}
