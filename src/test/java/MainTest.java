package org.example;

import org.example.server.RaftConfig;
import org.junit.jupiter.api.Test;

import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

class MainTest {
    @Test
    void acceptsAllConfiguredNodeIds() {
        assertEquals(0, Main.parseNodeId(new String[]{"0"}));
        assertEquals(1, Main.parseNodeId(new String[]{"1"}));
        assertEquals(2, Main.parseNodeId(new String[]{"2"}));
    }

    @Test
    void rejectsMissingOrExtraArguments() {
        assertThrows(IllegalArgumentException.class, () -> Main.parseNodeId(new String[]{}));
        assertThrows(IllegalArgumentException.class, () -> Main.parseNodeId(new String[]{"0", "1"}));
    }

    @Test
    void rejectsNonNumericAndOutOfRangeIds() {
        assertThrows(IllegalArgumentException.class, () -> Main.parseNodeId(new String[]{"abc"}));
        assertThrows(IllegalArgumentException.class, () -> Main.parseNodeId(new String[]{"-1"}));
        assertThrows(IllegalArgumentException.class, () -> Main.parseNodeId(new String[]{"3"}));
    }

    @Test
    void configuresThreeDistinctRaftPeers() {
        assertEquals(3, RaftConfig.PEERS.size());
        assertEquals(
                List.of("node0", "node1", "node2"),
                RaftConfig.PEERS.stream().map(peer -> peer.getId().toString()).toList()
        );
    }
}
