package org.example.server;

import org.apache.ratis.conf.RaftProperties;
import org.apache.ratis.grpc.GrpcConfigKeys;
import org.apache.ratis.protocol.RaftGroup;
import org.apache.ratis.protocol.RaftPeer;
import org.apache.ratis.server.RaftServer;
import org.apache.ratis.server.RaftServerConfigKeys;
import org.apache.ratis.server.storage.RaftStorage;
import org.example.statemachine.SimpleStateMachine;

import java.io.File;
import java.io.IOException;
import java.util.Collections;

public class RaftNode {
    private static final long SNAPSHOT_THRESHOLD = 64;
    private static final long SNAPSHOT_CREATION_GAP = 16;
    private static final int LOG_PURGE_GAP = 64;
    private static final long LOG_PRESERVATION_COUNT = 16;

    private final int nodeId;
    private final RaftServer server;
    private final SimpleStateMachine stateMachine;
    private LeaderChangeLogger leaderChangeLogger;

    public RaftNode(int nodeId) throws Exception {
        this.nodeId = nodeId;
        RaftPeer peer = RaftConfig.getPeer(nodeId);
        RaftProperties properties = new RaftProperties();
        GrpcConfigKeys.Server.setHost(properties, RaftConfig.getBindHost());
        GrpcConfigKeys.Server.setPort(properties, RaftConfig.getPort(peer));

        String dataRoot = System.getenv("RAFT_DATA_ROOT");
        if (dataRoot == null || dataRoot.isBlank()) {
            dataRoot = "data/cluster";
        }
        File storageDir = new File(dataRoot, "node" + nodeId);
        RaftServerConfigKeys.setStorageDir(properties, Collections.singletonList(storageDir));
        ReadModeConfig.Settings readSettings = ReadModeConfig.configure(properties);
        ReadModeConfig.printEffective(nodeId, properties, readSettings);
        RaftServerConfigKeys.Snapshot.setAutoTriggerEnabled(properties, true);
        RaftServerConfigKeys.Snapshot.setAutoTriggerThreshold(properties, SNAPSHOT_THRESHOLD);
        RaftServerConfigKeys.Snapshot.setCreationGap(properties, SNAPSHOT_CREATION_GAP);
        RaftServerConfigKeys.Log.setPurgeUptoSnapshotIndex(properties, true);
        RaftServerConfigKeys.Log.setPurgeGap(properties, LOG_PURGE_GAP);
        RaftServerConfigKeys.Log.setPurgePreservationLogNum(properties, LOG_PRESERVATION_COUNT);

        File groupDir = new File(storageDir, RaftConfig.GROUP_UUID);
        boolean recovering = groupDir.exists();
        RaftStorage.StartupOption startupOption = recovering
                ? RaftStorage.StartupOption.RECOVER
                : RaftStorage.StartupOption.FORMAT;
        RaftGroup group = recovering
                ? RaftGroup.valueOf(RaftConfig.GROUP_ID)
                : RaftConfig.GROUP;

        stateMachine = new SimpleStateMachine();
        server = RaftServer.newBuilder()
                .setServerId(peer.getId())
                .setGroup(group)
                .setProperties(properties)
                .setStateMachine(stateMachine)
                .setOption(startupOption)
                .build();
    }

    public void start() throws Exception {
        server.start();
        leaderChangeLogger = new LeaderChangeLogger(server, nodeId);
        leaderChangeLogger.start();
        System.out.println("Raft node " + nodeId + " started.");
    }

    public boolean isLeaderReady() throws IOException {
        return server.getDivision(RaftConfig.GROUP_ID).getInfo().isLeaderReady();
    }

    public long getLatestSnapshotIndex() throws IOException {
        var snapshot = server.getDivision(RaftConfig.GROUP_ID).getStateMachine().getLatestSnapshot();
        return snapshot == null ? 0 : snapshot.getIndex();
    }

    public long getLogStartIndex() throws IOException {
        return server.getDivision(RaftConfig.GROUP_ID).getRaftLog().getStartIndex();
    }

    public long takeSnapshot() throws IOException {
        return stateMachine.takeSnapshot();
    }

    public void close() throws Exception {
        if (leaderChangeLogger != null) leaderChangeLogger.close();
        server.close();
    }
}


