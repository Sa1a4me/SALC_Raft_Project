package org.example.server;

import org.apache.ratis.protocol.RaftGroup;
import org.apache.ratis.protocol.RaftGroupId;
import org.apache.ratis.protocol.RaftPeer;
import org.apache.ratis.protocol.RaftPeerId;

import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

public final class RaftConfig {
    public static final String GROUP_UUID = "02511d47-d67c-49a3-9011-abb3109a44c1";
    private static final List<String> PEER_IDS = List.of("node0", "node1", "node2");

    public static final List<RaftPeer> PEERS = loadPeers();
    public static final RaftPeer NODE_0 = PEERS.get(0);
    public static final RaftPeer NODE_1 = PEERS.get(1);
    public static final RaftPeer NODE_2 = PEERS.get(2);
    public static final RaftGroupId GROUP_ID = RaftGroupId.valueOf(UUID.fromString(GROUP_UUID));
    public static final RaftGroup GROUP = RaftGroup.valueOf(GROUP_ID, PEERS);

    private RaftConfig() {
    }

    public static RaftPeer getPeer(int id) {
        if (id < 0 || id >= PEERS.size()) {
            throw new IllegalArgumentException("nodeId must be 0, 1, or 2.");
        }
        return PEERS.get(id);
    }

    public static int getPort(RaftPeer peer) {
        String address = peer.getAddress();
        int separator = address.lastIndexOf(':');
        if (separator <= 0 || separator == address.length() - 1) {
            throw new IllegalArgumentException("Peer address must have the form host:port: " + address);
        }
        int port = Integer.parseInt(address.substring(separator + 1));
        if (port < 1 || port > 65535) {
            throw new IllegalArgumentException("Peer port is outside 1..65535: " + port);
        }
        return port;
    }

    public static String getBindHost() {
        String configured = System.getenv("RAFT_BIND_HOST");
        return configured == null || configured.isBlank() ? "127.0.0.1" : configured.trim();
    }

    public static List<RaftPeer> parsePeers(String configured) {
        String[] entries = configured.split(",");
        if (entries.length != PEER_IDS.size()) {
            throw new IllegalArgumentException("RAFT_PEERS must list exactly three peers: "
                    + "node0@host:9870,node1@host:9871,node2@host:9872");
        }

        List<RaftPeer> peers = new ArrayList<>(entries.length);
        for (int i = 0; i < entries.length; i++) {
            String[] parts = entries[i].trim().split("@", 2);
            if (parts.length != 2 || !PEER_IDS.get(i).equals(parts[0].trim())) {
                throw new IllegalArgumentException("RAFT_PEERS entries must be ordered node0, node1, node2; "
                        + "invalid entry: " + entries[i]);
            }
            String address = parts[1].trim();
            if (address.isBlank()) {
                throw new IllegalArgumentException("Peer address must not be blank for " + PEER_IDS.get(i));
            }
            RaftPeer peer = peer(PEER_IDS.get(i), address);
            getPort(peer);
            peers.add(peer);
        }
        if (peers.stream().map(RaftPeer::getAddress).distinct().count() != peers.size()) {
            throw new IllegalArgumentException("RAFT_PEERS must contain three distinct host:port addresses");
        }
        return List.copyOf(peers);
    }

    private static List<RaftPeer> loadPeers() {
        String configured = System.getenv("RAFT_PEERS");
        if (configured == null || configured.isBlank()) {
            return List.of(
                    peer("node0", "127.0.0.1:9870"),
                    peer("node1", "127.0.0.1:9871"),
                    peer("node2", "127.0.0.1:9872")
            );
        }
        return parsePeers(configured);
    }

    private static RaftPeer peer(String id, String address) {
        return RaftPeer.newBuilder()
                .setId(RaftPeerId.valueOf(id))
                .setAddress(address)
                .build();
    }
}
