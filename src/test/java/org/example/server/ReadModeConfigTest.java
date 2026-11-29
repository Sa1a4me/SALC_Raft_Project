package org.example.server;

import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.server.RaftServerConfigKeys;
import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class ReadModeConfigTest {
    @Test
    void unsetModeKeepsRatisDefaults() {
        var properties = new RaftProperties();
        var settings = ReadModeConfig.configure(null, null, null, properties);
        assertEquals("DEFAULT", settings.mode());
        assertEquals(RaftServerConfigKeys.Read.OPTION_DEFAULT, settings.option());
        assertEquals(RaftServerConfigKeys.Read.LEADER_LEASE_ENABLED_DEFAULT, settings.leaseEnabled());
    }

    @Test
    void b1UsesLinearizableReadWithoutLeaderLease() {
        var settings = ReadModeConfig.configure("B1", null, null, new RaftProperties());
        assertEquals(RaftServerConfigKeys.Read.Option.LINEARIZABLE, settings.option());
        assertFalse(settings.leaseEnabled());
    }

    @Test
    void b2AndB3UseLinearizableReadsWithDifferentRatios() {
        var b2 = ReadModeConfig.configure("B2", null, null, new RaftProperties());
        var b3 = ReadModeConfig.configure("B3", null, null, new RaftProperties());
        assertEquals(RaftServerConfigKeys.Read.Option.LINEARIZABLE, b2.option());
        assertEquals(0.2, b2.leaseRatio());
        assertTrue(b2.leaseEnabled());
        assertEquals(RaftServerConfigKeys.Read.Option.LINEARIZABLE, b3.option());
        assertEquals(RaftServerConfigKeys.Read.LEADER_LEASE_TIMEOUT_RATIO_DEFAULT, b3.leaseRatio());
        assertTrue(b3.leaseEnabled());
    }

    @Test
    void rejectsUnknownModesAndUnsafeRatios() {
        assertThrows(IllegalArgumentException.class,
                () -> ReadModeConfig.configure("B4", null, null, new RaftProperties()));
        assertThrows(IllegalArgumentException.class,
                () -> ReadModeConfig.configure("B2", "1.1", null, new RaftProperties()));
    }
}