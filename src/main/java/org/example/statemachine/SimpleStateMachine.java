package org.example.statemachine;

import org.apache.ratis.io.MD5Hash;
import org.apache.ratis.proto.RaftProtos.LogEntryProto;
import org.apache.ratis.protocol.Message;
import org.apache.ratis.protocol.RaftGroupId;
import org.apache.ratis.protocol.RaftPeerId;
import org.apache.ratis.server.RaftServer;
import org.apache.ratis.server.protocol.TermIndex;
import org.apache.ratis.server.storage.FileInfo;
import org.apache.ratis.server.storage.RaftStorage;
import org.apache.ratis.statemachine.StateMachine;
import org.apache.ratis.statemachine.TransactionContext;
import org.apache.ratis.statemachine.impl.BaseStateMachine;
import org.apache.ratis.statemachine.impl.SimpleStateMachineStorage;
import org.apache.ratis.statemachine.impl.SingleFileSnapshotInfo;
import org.apache.ratis.thirdparty.com.google.protobuf.ByteString;
import org.apache.ratis.util.MD5FileUtil;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.ObjectInputStream;
import java.io.ObjectOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Base64;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;

/** Replicated key-value state machine with durable Ratis snapshots. */
public class SimpleStateMachine extends BaseStateMachine implements StateMachine.EventApi {
    private final Map<String, String> values = new ConcurrentHashMap<>();
    private final SimpleStateMachineStorage storage = new SimpleStateMachineStorage();

    @Override
    public void notifyLeaderChanged(org.apache.ratis.protocol.RaftGroupMemberId memberId,
                                    RaftPeerId leaderId) {
        System.out.println(memberId.getPeerId() + " sees leader " + leaderId + ".");
    }

    @Override
    public void initialize(RaftServer server, RaftGroupId groupId, RaftStorage raftStorage) throws IOException {
        super.initialize(server, groupId, raftStorage);
        storage.init(raftStorage);
        reinitialize();
    }

    @Override
    public void reinitialize() throws IOException {
        load(storage.loadLatestSnapshot());
    }

    @Override
    public SimpleStateMachineStorage getStateMachineStorage() {
        return storage;
    }

    @Override
    public synchronized long takeSnapshot() throws IOException {
        TermIndex applied = getLastAppliedTermIndex();
        if (applied == null) {
            throw new IOException("Cannot snapshot before any log entry has been applied");
        }
        File snapshotFile = storage.getSnapshotFile(applied.getTerm(), applied.getIndex());
        try (ObjectOutputStream out = new ObjectOutputStream(
                new BufferedOutputStream(Files.newOutputStream(snapshotFile.toPath())))) {
            out.writeObject(new TreeMap<>(values));
        }
        MD5Hash digest = MD5FileUtil.computeAndSaveMd5ForFile(snapshotFile);
        storage.updateLatestSnapshot(new SingleFileSnapshotInfo(
                new FileInfo(snapshotFile.toPath(), digest), applied));
        return applied.getIndex();
    }

    private synchronized void load(SingleFileSnapshotInfo snapshot) throws IOException {
        if (snapshot == null) {
            return;
        }
        Path snapshotPath = snapshot.getFile().getPath();
        if (!Files.exists(snapshotPath)) {
            throw new IOException("Snapshot file does not exist: " + snapshotPath);
        }
        MD5Hash digest = snapshot.getFile().getFileDigest();
        if (digest != null) {
            MD5FileUtil.verifySavedMD5(snapshotPath.toFile(), digest);
        }
        try (ObjectInputStream in = new ObjectInputStream(
                new BufferedInputStream(Files.newInputStream(snapshotPath)))) {
            Object saved = in.readObject();
            if (!(saved instanceof Map<?, ?> snapshotValues)) {
                throw new IOException("Unexpected snapshot data in " + snapshotPath);
            }
            values.clear();
            for (Map.Entry<?, ?> entry : snapshotValues.entrySet()) {
                if (!(entry.getKey() instanceof String key) || !(entry.getValue() instanceof String value)) {
                    throw new IOException("Snapshot contains a non-string key or value");
                }
                values.put(key, value);
            }
        } catch (ClassNotFoundException e) {
            throw new IOException("Could not read snapshot " + snapshotPath, e);
        }
        updateLastAppliedTermIndex(snapshot.getTermIndex());
    }

    @Override
    public synchronized CompletableFuture<Message> applyTransaction(TransactionContext trx) {
        final LogEntryProto entry = trx.getLogEntry();
        final String[] fields = entry.getStateMachineLogEntry().getLogData().toStringUtf8().split("\t", -1);
        try {
            final String result;
            if (fields.length == 3 && "PUT".equals(fields[0])) {
                values.put(decode(fields[1]), decode(fields[2]));
                result = "OK";
            } else if (fields.length == 2 && "DELETE".equals(fields[0])) {
                result = values.remove(decode(fields[1])) == null ? "NOT_FOUND" : "OK";
            } else {
                throw new IllegalArgumentException("Invalid write command");
            }
            updateLastAppliedTermIndex(TermIndex.valueOf(entry));
            return CompletableFuture.completedFuture(message(result));
        } catch (RuntimeException error) {
            return CompletableFuture.failedFuture(error);
        }
    }

    @Override
    public CompletableFuture<Message> query(Message request) {
        final String[] fields = request.getContent().toStringUtf8().split("\t", -1);
        if (fields.length != 2 || !"GET".equals(fields[0])) {
            return CompletableFuture.failedFuture(new IllegalArgumentException("Expected GET command"));
        }
        final String value = values.get(decode(fields[1]));
        final String result = value == null ? "NOT_FOUND" : "VALUE\t" + encode(value);
        return CompletableFuture.completedFuture(message(result));
    }

    private static Message message(String value) {
        return Message.valueOf(ByteString.copyFromUtf8(value));
    }

    private static String decode(String value) {
        return new String(Base64.getUrlDecoder().decode(value), StandardCharsets.UTF_8);
    }

    private static String encode(String value) {
        return Base64.getUrlEncoder().withoutPadding().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }
}
