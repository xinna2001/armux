package com.limelight.pockethud;

import android.annotation.SuppressLint;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.os.Process;

import com.limelight.LimeLog;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Ultra-low-latency (20ms frame) live microphone return engine.
 * Captures 16kHz mono PCM_16BIT via Android VOICE_COMMUNICATION with hardware AEC + NS
 * and streams 12-byte "PHUD" framed UDP packets directly to Mac host:48010 (BlackHole 2ch).
 */
public final class PocketHudMicStreamer {
    public static final int SAMPLE_RATE = 16000;
    public static final int CHANNELS = 1;
    public static final int FRAME_MS = 20;
    public static final int SAMPLES_PER_FRAME = (SAMPLE_RATE * FRAME_MS) / 1000; // 320 samples
    public static final int PCM_BYTES_PER_FRAME = SAMPLES_PER_FRAME * 2; // 640 bytes
    public static final int HEADER_BYTES = 12;
    public static final int PACKET_BYTES = HEADER_BYTES + PCM_BYTES_PER_FRAME; // 652 bytes

    private final String hostAddress;
    private final int udpPort;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final AtomicBoolean muted = new AtomicBoolean(false);
    private Thread workerThread;

    public PocketHudMicStreamer(String hostAddress, int udpPort) {
        this.hostAddress = hostAddress;
        this.udpPort = udpPort;
    }

    public static void writePhudHeader(byte[] packet, int seq, int sampleRate, int channels) {
        packet[0] = 'P';
        packet[1] = 'H';
        packet[2] = 'U';
        packet[3] = 'D';
        packet[4] = (byte) ((seq >>> 24) & 0xFF);
        packet[5] = (byte) ((seq >>> 16) & 0xFF);
        packet[6] = (byte) ((seq >>> 8) & 0xFF);
        packet[7] = (byte) (seq & 0xFF);
        packet[8] = (byte) ((sampleRate >>> 8) & 0xFF);
        packet[9] = (byte) (sampleRate & 0xFF);
        packet[10] = (byte) ((channels >>> 8) & 0xFF);
        packet[11] = (byte) (channels & 0xFF);
    }

    public boolean isRunning() {
        return running.get();
    }

    public boolean isMuted() {
        return muted.get();
    }

    public void setMuted(boolean mute) {
        muted.set(mute);
    }

    public synchronized void start() {
        if (running.getAndSet(true)) {
            return;
        }
        workerThread = new Thread(new Runnable() {
            @Override
            public void run() {
                captureLoop();
            }
        }, "PocketHUD-MicStreamer");
        workerThread.setDaemon(true);
        workerThread.start();
    }

    public synchronized void stop() {
        if (!running.getAndSet(false)) {
            return;
        }
        if (workerThread != null) {
            workerThread.interrupt();
            try {
                workerThread.join(600);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            workerThread = null;
        }
    }

    @SuppressLint("MissingPermission")
    private AudioRecord createAudioRecord(int minBufBytes) {
        int bufSize = Math.max(minBufBytes * 2, PCM_BYTES_PER_FRAME * 4);
        int[] sources = new int[] {
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                MediaRecorder.AudioSource.MIC
        };
        for (int src : sources) {
            try {
                AudioRecord rec = new AudioRecord(
                        src,
                        SAMPLE_RATE,
                        AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT,
                        bufSize);
                if (rec.getState() == AudioRecord.STATE_INITIALIZED) {
                    return rec;
                }
                rec.release();
            } catch (Throwable t) {
                LimeLog.warning("AudioRecord init failed for source " + src + ": " + t);
            }
        }
        return null;
    }

    private void captureLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);

        int minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        if (minBuf <= 0) {
            LimeLog.severe("PocketHudMicStreamer invalid minBufferSize: " + minBuf);
            running.set(false);
            return;
        }

        AudioRecord recorder = null;
        AcousticEchoCanceler aec = null;
        NoiseSuppressor ns = null;
        DatagramSocket socket = null;

        try {
            InetAddress destAddr = InetAddress.getByName(hostAddress);
            socket = new DatagramSocket();
            try {
                socket.setTrafficClass(0x10); // IPTOS_LOWDELAY
            } catch (Throwable ignored) {}

            recorder = createAudioRecord(minBuf);
            if (recorder == null) {
                LimeLog.severe("PocketHudMicStreamer failed to initialize AudioRecord");
                return;
            }

            int sessionId = recorder.getAudioSessionId();
            if (AcousticEchoCanceler.isAvailable()) {
                try {
                    aec = AcousticEchoCanceler.create(sessionId);
                    if (aec != null) {
                        aec.setEnabled(true);
                    }
                } catch (Throwable ignored) {}
            }
            if (NoiseSuppressor.isAvailable()) {
                try {
                    ns = NoiseSuppressor.create(sessionId);
                    if (ns != null) {
                        ns.setEnabled(true);
                    }
                } catch (Throwable ignored) {}
            }

            recorder.startRecording();
            LimeLog.info("PocketHudMicStreamer started -> " + hostAddress + ":" + udpPort);

            byte[] packetBuf = new byte[PACKET_BYTES];
            short[] pcmShorts = new short[SAMPLES_PER_FRAME];
            ByteBuffer leConverter = ByteBuffer.wrap(packetBuf, HEADER_BYTES, PCM_BYTES_PER_FRAME)
                    .order(ByteOrder.LITTLE_ENDIAN);
            DatagramPacket dgram = new DatagramPacket(packetBuf, PACKET_BYTES, destAddr, udpPort);
            int seq = 0;

            while (running.get() && !Thread.currentThread().isInterrupted()) {
                int totalRead = 0;
                while (totalRead < SAMPLES_PER_FRAME && running.get()) {
                    int r = recorder.read(pcmShorts, totalRead, SAMPLES_PER_FRAME - totalRead);
                    if (r <= 0) {
                        break;
                    }
                    totalRead += r;
                }
                if (totalRead < SAMPLES_PER_FRAME) {
                    continue;
                }

                if (muted.get()) {
                    continue;
                }

                writePhudHeader(packetBuf, seq++, SAMPLE_RATE, CHANNELS);
                leConverter.position(0);
                leConverter.asShortBuffer().put(pcmShorts, 0, SAMPLES_PER_FRAME);

                try {
                    socket.send(dgram);
                } catch (Throwable sendErr) {
                    // Transient UDP error during network handover; keep streaming alive
                }
            }
        } catch (Throwable t) {
            LimeLog.severe("PocketHudMicStreamer terminated with error: " + t);
        } finally {
            running.set(false);
            if (aec != null) {
                try { aec.release(); } catch (Throwable ignored) {}
            }
            if (ns != null) {
                try { ns.release(); } catch (Throwable ignored) {}
            }
            if (recorder != null) {
                try {
                    if (recorder.getRecordingState() == AudioRecord.RECORDSTATE_RECORDING) {
                        recorder.stop();
                    }
                } catch (Throwable ignored) {}
                try { recorder.release(); } catch (Throwable ignored) {}
            }
            if (socket != null) {
                socket.close();
            }
            LimeLog.info("PocketHudMicStreamer stopped cleanly");
        }
    }
}
