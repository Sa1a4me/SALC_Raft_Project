package org.example.server;

import org.apache.ratis.protocol.RaftPeer;
import org.junit.jupiter.api.Test;

import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

class RaftConfigTest {
    @Test
    void parsesPeerAddressesForSeparateComputers() {
        List<RaftPeer> peers = RaftConfig.parsePeers(
                "node0@192.168.1.10:9870,node1@192.168.1.11:9871,node2@192.168.1.12:9872");

        assertEquals(List.of("node0", "node1", "node2"),
                peers.stream().map(peer -> peer.getId().toString()).toList());
        assertEquals("192.168.1.11:9871", peers.get(1).getAddress());
        assertEquals(9872, RaftConfig.getPort(peers.get(2)));
    }

    @Test
    void rejectsIncompleteOrDuplicatePeerAddresses() {
        assertThrows(IllegalArgumentException.class,
                () -> RaftConfig.parsePeers("node0@192.168.1.10:9870,node1@192.168.1.11:9871"));
        assertThrows(IllegalArgumentException.class,
                () -> RaftConfig.parsePeers("node0@192.168.1.10:9870,node1@192.168.1.10:9870,node2@192.168.1.12:9872"));
    }
}
