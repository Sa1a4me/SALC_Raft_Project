package org.example;

import org.junit.jupiter.api.Assumptions;

import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.nio.file.Files;
import java.nio.file.Path;

/** Shared guard for integration tests that start real local Raft nodes. */
final class SafeClusterTestEnvironment {
    private static final String EXPECTED_PEERS =
            "node0@127.0.0.1:19870,node1@127.0.0.1:19871,node2@127.0.0.1:19872";
    private static final int[] PORTS = {19870, 19871, 19872};

    private SafeClusterTestEnvironment() {
    }

    static void requireSafeClusterEnvironment() {
        Assumptions.assumeTrue(EXPECTED_PEERS.equals(System.getenv("RAFT_PEERS")),
                "Skipping cluster test: set RAFT_PEERS to the isolated 19870-19872 localhost peers.");

        String configuredRoot = System.getenv("RAFT_DATA_ROOT");
        Assumptions.assumeTrue(configuredRoot != null && !configuredRoot.isBlank(),
                "Skipping cluster test: RAFT_DATA_ROOT must point to a new temporary directory.");

        Path root = Path.of(configuredRoot).toAbsolutePath().normalize();
        Path temp = Path.of(System.getProperty("java.io.tmpdir")).toAbsolutePath().normalize();
        Path project = Path.of(System.getProperty("user.dir")).toAbsolutePath().normalize();
        String rootText = root.toString().toLowerCase();
        Assumptions.assumeTrue(root.startsWith(temp) && !root.startsWith(project)
                        && !rootText.startsWith("c:\\raftdata") && !Files.exists(root),
                "Skipping cluster test: RAFT_DATA_ROOT must be a new folder under the system temp directory, "
                        + "outside the project and C:\\RaftData.");

        for (int port : PORTS) {
            Assumptions.assumeTrue(isPortAvailable(port),
                    "Skipping cluster test: localhost port " + port + " is already in use.");
        }
    }

    private static boolean isPortAvailable(int port) {
        try (ServerSocket socket = new ServerSocket()) {
            socket.setReuseAddress(false);
            socket.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), port));
            return true;
        } catch (Exception unavailable) {
            return false;
        }
    }
}
