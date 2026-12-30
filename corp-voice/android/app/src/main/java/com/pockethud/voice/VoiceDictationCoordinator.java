package com.pockethud.voice;

import android.Manifest;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.speech.RecognitionListener;
import android.speech.RecognizerIntent;
import android.speech.SpeechRecognizer;

import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Coordinates Hold-to-Speak ("按住说话") across Mac DoubaoIme (Fn) and Android SpeechRecognizer:
 * 1. Priority 1: Sends `DICT_BEGIN:<8-hex-id>` on `:48020` PHV1 CMD_KEY (never sends WAKE_OPTION).
 *    - If Mac replies `DICT:<id>:FN`: Mac holds `Fn` for DoubaoIme while phone streams 16kHz PCM audio
 *      uplink (temporarily unmuting uplink without mutating user's mute toggle) + `DICT_KEEP:<id>` every 1s;
 *      releasing finger sends `DICT_END:<id>`.
 * 2. Priority 2: If Mac replies `DICT:<id>:PHONE`: automatically checks Android system SpeechRecognizer.
 *    - If available: pauses background AudioRecord uplink to avoid mic contention, streams live partial
 *      transcript to Headset HUD, keeps `<id>` alive with `DICT_KEEP:<id>` every 1s, and on release sends
 *      `DICT_TEXT:<id>:<chunk>` (strictly <= 1024 UTF-8 bytes per packet) followed by `DICT_END:<id>` after ack.
 *    - If neither Mac Fn nor Android SpeechRecognizer is available: immediately sends `DICT_END:<id>` and
 *      surfaces `"电脑、手机听写不可用"`.
 * 3. Lost-receipt & focus safety ("丢回执先 END，防止重复输入"):
 *    - On receipt timeout or superseded press, always emits `DICT_END:<id>` first and NEVER re-sends `DICT_TEXT`
 *      blindly; if Mac replies `DICT:<id>:BLOCKED` on focus change/lock, preserves the recognized draft locally.
 */
public final class VoiceDictationCoordinator {
    public static final String UNAVAILABLE_MESSAGE = "电脑、手机听写不可用";
    public static final String BLOCKED_FOCUS_MESSAGE = "电脑输入框不可用或已锁屏";
    public static final String DRAFT_SAVED_ON_BLOCKED_MESSAGE = "输入框焦点已变化，草稿已保留（未误发）";
    public static final String INSERTED_MESSAGE = "已插入文字";
    public static final String STOPPED_MESSAGE = "语音输入已结束";
    public static final String TIMEOUT_SAFE_END_MESSAGE = "听写响应超时，已停止以防重复输入";

    public static final int MAX_DICT_WIRE_BYTES = 1024;
    public static final long KEEPALIVE_INTERVAL_MS = 1000L;
    public static final long BEGIN_ACK_TIMEOUT_MS = 1200L;
    public static final long PHONE_FINALIZE_WAIT_MS = 850L;
    public static final long TEXT_ACK_TIMEOUT_MS = 1500L;

    private static final String DICT_BEGIN_PREFIX = "DICT_BEGIN:";
    private static final String DICT_KEEP_PREFIX = "DICT_KEEP:";
    private static final String DICT_END_PREFIX = "DICT_END:";
    private static final String DICT_TEXT_PREFIX = "DICT_TEXT:";
    private static final String DICT_META_PREFIX = "DICT:";
    private static final String DICT_REASON_PREFIX = "DICT_REASON:";

    private static final SecureRandom RNG = new SecureRandom();
    private static final char[] LOWER_HEX = "0123456789abcdef".toCharArray();

    public enum State {
        IDLE,
        AWAITING_BEGIN_ACK,
        MAC_FN_HOLDING,
        PHONE_LISTENING,
        PHONE_FINALIZING,
        AWAITING_TEXT_ACK
    }

    public interface CommandTransport {
        boolean isVoiceSessionConnected();
        boolean sendCommand(String wireCmd);
        void setTemporaryFnMicUnmute(boolean active);
        void setPhoneRecognizerCapturing(boolean capturing);
    }

    public interface SpeechEngine {
        interface Callback {
            void onPartialText(String partial);
            void onFinalText(String finalText);
            void onError(int errorCode, boolean unavailable);
        }

        boolean isRecognitionAvailable(Context context);
        boolean startListening(Context context, Callback callback);
        void stopListening();
        void cancel();
    }

    public interface Scheduler {
        void postDelayed(Runnable r, long delayMs);
        void removeCallbacks(Runnable r);
    }

    public interface UiObserver {
        void onDictationStateChanged(boolean active, String modeBadge, String liveText, String releaseHint);
        void onDictationToast(String message, boolean openHeadsetKeyboard);
    }

    public static final class HandlerScheduler implements Scheduler {
        private final Handler handler;

        public HandlerScheduler(Handler handler) {
            this.handler = handler;
        }

        @Override
        public void postDelayed(Runnable r, long delayMs) {
            if (handler != null && r != null) {
                handler.postDelayed(r, delayMs);
            }
        }

        @Override
        public void removeCallbacks(Runnable r) {
            if (handler != null && r != null) {
                handler.removeCallbacks(r);
            }
        }
    }

    public static final class AndroidSpeechEngine implements SpeechEngine {
        private SpeechRecognizer recognizer = null;

        @Override
        public boolean isRecognitionAvailable(Context context) {
            if (context == null) return false;
            try {
                return SpeechRecognizer.isRecognitionAvailable(context);
            } catch (Throwable t) {
                return false;
            }
        }

        @Override
        public boolean startListening(Context context, final Callback callback) {
            cancel();
            if (context == null || !isRecognitionAvailable(context)) {
                return false;
            }
            try {
                SpeechRecognizer sr = Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
                        ? SpeechRecognizer.createOnDeviceSpeechRecognizer(context.getApplicationContext())
                        : SpeechRecognizer.createSpeechRecognizer(context.getApplicationContext());
                if (sr == null) {
                    return false;
                }
                this.recognizer = sr;
                sr.setRecognitionListener(new RecognitionListener() {
                    @Override public void onReadyForSpeech(Bundle params) {}
                    @Override public void onBeginningOfSpeech() {}
                    @Override public void onRmsChanged(float rmsdB) {}
                    @Override public void onBufferReceived(byte[] buffer) {}
                    @Override public void onEndOfSpeech() {}
                    @Override public void onEvent(int eventType, Bundle params) {}

                    @Override
                    public void onPartialResults(Bundle partialResults) {
                        String text = extractFirstNonEmpty(partialResults);
                        if (!text.isEmpty() && callback != null) {
                            callback.onPartialText(text);
                        }
                    }

                    @Override
                    public void onResults(Bundle results) {
                        String text = extractFirstNonEmpty(results);
                        if (callback != null) {
                            callback.onFinalText(text);
                        }
                    }

                    @Override
                    public void onError(int error) {
                        boolean unavail = (error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS
                                || error == SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED
                                || error == SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE);
                        if (callback != null) {
                            callback.onError(error, unavail);
                        }
                    }
                });

                Intent intent = new Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH);
                intent.putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM);
                intent.putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true);
                intent.putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true);
                intent.putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1);
                sr.startListening(intent);
                return true;
            } catch (Throwable t) {
                cancel();
                return false;
            }
        }

        @Override
        public void stopListening() {
            SpeechRecognizer sr = this.recognizer;
            if (sr != null) {
                try {
                    sr.stopListening();
                } catch (Throwable ignored) {}
            }
        }

        @Override
        public void cancel() {
            SpeechRecognizer sr = this.recognizer;
            this.recognizer = null;
            if (sr != null) {
                try { sr.cancel(); } catch (Throwable ignored) {}
                try { sr.destroy(); } catch (Throwable ignored) {}
            }
        }

        private static String extractFirstNonEmpty(Bundle b) {
            if (b == null) return "";
            ArrayList<String> list = b.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION);
            if (list == null) return "";
            for (String s : list) {
                if (s != null && !s.trim().isEmpty()) {
                    return s.trim();
                }
            }
            return "";
        }
    }

    private static final VoiceDictationCoordinator INSTANCE = new VoiceDictationCoordinator(
            new CommandTransport() {
                @Override
                public boolean isVoiceSessionConnected() {
                    return VoiceDuplexService.isSessionConnected();
                }

                @Override
                public boolean sendCommand(String wireCmd) {
                    return VoiceDuplexService.sendShortcutToMac(wireCmd);
                }

                @Override
                public void setTemporaryFnMicUnmute(boolean active) {
                    VoiceDuplexService.setDictationFnMicOverride(active);
                }

                @Override
                public void setPhoneRecognizerCapturing(boolean capturing) {
                    VoiceDuplexService.setPhoneLocalDictationCapturing(capturing);
                }
            },
            new AndroidSpeechEngine(),
            new HandlerScheduler(new Handler(Looper.getMainLooper())));

    public static VoiceDictationCoordinator get() {
        return INSTANCE;
    }

    private final Object lock = new Object();
    private final CommandTransport transport;
    private final SpeechEngine speechEngine;
    private final Scheduler scheduler;

    private Context appContext = null;
    private UiObserver uiObserver = null;
    private State state = State.IDLE;
    private String activeDictId = "";
    private boolean fingerHeld = false;
    private boolean endSentForActiveId = false;
    private String earlyFinal = null;
    private String livePartialTranscript = "";
    private String pendingSentTranscript = "";
    private String lastRetainedDraft = "";
    private String activeBlockedReason = null;

    private final Runnable keepaliveRunnable = new Runnable() {
        @Override
        public void run() {
            String idToKeep = "";
            boolean reschedule = false;
            synchronized (lock) {
                if (!activeDictId.isEmpty()
                        && (state == State.MAC_FN_HOLDING
                        || state == State.PHONE_LISTENING
                        || state == State.PHONE_FINALIZING)) {
                    idToKeep = activeDictId;
                    reschedule = true;
                }
            }
            if (!idToKeep.isEmpty()) {
                transport.sendCommand(DICT_KEEP_PREFIX + idToKeep);
                if (reschedule) {
                    scheduler.postDelayed(this, KEEPALIVE_INTERVAL_MS);
                }
            }
        }
    };

    private final Runnable beginAckTimeoutRunnable = new Runnable() {
        @Override
        public void run() {
            String timedOutId = "";
            synchronized (lock) {
                if (state != State.AWAITING_BEGIN_ACK || activeDictId.isEmpty()) {
                    return;
                }
                timedOutId = activeDictId;
                markIdleAndPrepareEndLocked();
            }
            // Rule: 丢回执先 END，防止重复输入
            transport.setTemporaryFnMicUnmute(false);
            transport.setPhoneRecognizerCapturing(false);
            transport.sendCommand(DICT_END_PREFIX + timedOutId);
            notifyStateIdle();
            notifyToast(TIMEOUT_SAFE_END_MESSAGE, false);
        }
    };

    private final Runnable phoneFinalizeTimeoutRunnable = new Runnable() {
        @Override
        public void run() {
            String fallbackText = "";
            String dictId = "";
            synchronized (lock) {
                if (state != State.PHONE_FINALIZING || activeDictId.isEmpty()) {
                    return;
                }
                dictId = activeDictId;
                fallbackText = livePartialTranscript;
            }
            speechEngine.cancel();
            transport.setPhoneRecognizerCapturing(false);
            commitPhoneRecognizedText(dictId, fallbackText);
        }
    };

    private final Runnable textAckTimeoutRunnable = new Runnable() {
        @Override
        public void run() {
            String timedOutId = "";
            synchronized (lock) {
                if (state != State.AWAITING_TEXT_ACK || activeDictId.isEmpty()) {
                    return;
                }
                timedOutId = activeDictId;
                if (!pendingSentTranscript.isEmpty()) {
                    lastRetainedDraft = pendingSentTranscript;
                }
                markIdleAndPrepareEndLocked();
            }
            // Rule: 丢回执先 END，防止重复输入（绝不盲目重发 DICT_TEXT）
            transport.sendCommand(DICT_END_PREFIX + timedOutId);
            notifyStateIdle();
            notifyToast(TIMEOUT_SAFE_END_MESSAGE, false);
        }
    };

    public VoiceDictationCoordinator(
            CommandTransport transport,
            SpeechEngine speechEngine,
            Scheduler scheduler
    ) {
        this.transport = transport;
        this.speechEngine = speechEngine;
        this.scheduler = scheduler;
    }

    public static String generateDictationIdHex() {
        byte[] b = new byte[4];
        RNG.nextBytes(b);
        char[] out = new char[8];
        for (int i = 0; i < 4; i++) {
            int v = b[i] & 0xFF;
            out[i * 2] = LOWER_HEX[v >>> 4];
            out[i * 2 + 1] = LOWER_HEX[v & 0x0F];
        }
        return new String(out);
    }

    public static boolean isValidDictationIdHex(String id) {
        if (id == null || id.length() != 8) return false;
        for (int i = 0; i < 8; i++) {
            char c = id.charAt(i);
            boolean ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            if (!ok) return false;
        }
        return true;
    }

    private static int utf8BytesForCodePoint(int cp) {
        if (cp <= 0x7F) return 1;
        if (cp <= 0x7FF) return 2;
        if (cp <= 0xFFFF) return 3;
        return 4;
    }

    /**
     * Splits recognized text into `DICT_TEXT:<8-hex-id>:<chunk>` frames where each frame is strictly
     * <= 1024 UTF-8 bytes and never splits a Unicode surrogate pair or multi-byte character.
     */
    public static List<String> chunkDictTextCommands(String id, String text) {
        if (!isValidDictationIdHex(id) || text == null || text.isEmpty()) {
            return Collections.emptyList();
        }
        String prefix = DICT_TEXT_PREFIX + id + ":";
        int prefixBytes = prefix.getBytes(StandardCharsets.UTF_8).length;
        int maxPayloadBytes = MAX_DICT_WIRE_BYTES - prefixBytes;
        if (maxPayloadBytes <= 4) {
            return Collections.emptyList();
        }
        List<String> out = new ArrayList<>();
        int start = 0;
        int curBytes = 0;
        int len = text.length();
        for (int i = 0; i < len; ) {
            int cp = text.codePointAt(i);
            int chars = Character.charCount(cp);
            int cpBytes = utf8BytesForCodePoint(cp);
            if (curBytes + cpBytes > maxPayloadBytes && start < i) {
                out.add(prefix + text.substring(start, i));
                start = i;
                curBytes = 0;
            }
            i += chars;
            curBytes += cpBytes;
        }
        if (start < len) {
            out.add(prefix + text.substring(start, len));
        }
        return out;
    }

    public void attachUi(Context context, UiObserver observer) {
        synchronized (lock) {
            if (context != null) {
                this.appContext = context.getApplicationContext();
            }
            this.uiObserver = observer;
        }
    }

    public void detachUi(UiObserver observer) {
        synchronized (lock) {
            if (this.uiObserver == observer) {
                this.uiObserver = null;
            }
        }
    }

    public State getState() {
        synchronized (lock) {
            return state;
        }
    }

    public boolean isActive() {
        synchronized (lock) {
            return state != State.IDLE;
        }
    }

    public String getActiveDictId() {
        synchronized (lock) {
            return activeDictId;
        }
    }

    public String getLastRetainedDraft() {
        synchronized (lock) {
            return lastRetainedDraft;
        }
    }

    private boolean hasRecordAudioPermission(Context ctx) {
        if (ctx == null) return false;
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.M
                || ctx.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
    }

    public void beginHold(Context context) {
        Context ctx = context != null ? context : this.appContext;
        if (ctx != null) {
            this.appContext = ctx.getApplicationContext();
        }

        // If any stale session is still open, send DICT_END first to prevent duplicate input!
        String staleIdToClose = "";
        synchronized (lock) {
            if (state != State.IDLE && !activeDictId.isEmpty() && !endSentForActiveId) {
                staleIdToClose = activeDictId;
            }
            cancelAllTimersLocked();
            markIdleAndPrepareEndLocked();
        }
        speechEngine.cancel();
        transport.setTemporaryFnMicUnmute(false);
        transport.setPhoneRecognizerCapturing(false);
        if (!staleIdToClose.isEmpty()) {
            transport.sendCommand(DICT_END_PREFIX + staleIdToClose);
        }

        if (!transport.isVoiceSessionConnected()) {
            boolean phoneSpeechOk = hasRecordAudioPermission(ctx) && speechEngine.isRecognitionAvailable(ctx);
            if (!phoneSpeechOk) {
                notifyToast(UNAVAILABLE_MESSAGE, true);
            } else {
                notifyToast("语音桥未就绪，请稍候重试或使用头显键盘", true);
            }
            return;
        }

        String newId = generateDictationIdHex();
        synchronized (lock) {
            this.activeDictId = newId;
            this.fingerHeld = true;
            this.endSentForActiveId = false;
            this.livePartialTranscript = "";
            this.pendingSentTranscript = "";
            this.activeBlockedReason = null;
            this.state = State.AWAITING_BEGIN_ACK;
        }

        // Keep mute intact until this press receives a positive FN acknowledgement.
        transport.setTemporaryFnMicUnmute(false);
        if (!transport.sendCommand(DICT_BEGIN_PREFIX + newId)) {
            synchronized (lock) {
                markIdleAndPrepareEndLocked();
            }
            transport.setTemporaryFnMicUnmute(false);
            notifyStateIdle();
            notifyToast("语音指令发送失败，请重试", false);
            return;
        }

        scheduler.postDelayed(beginAckTimeoutRunnable, BEGIN_ACK_TIMEOUT_MS);
        notifyUiState(true, "正在连接听写", "准备语音输入...", "松开输入");
    }

    public void endHold() {
        String idToEndImmediately = "";
        boolean shouldStopPhoneRecognizer = false;
        String finalResult = null, finalId = null;
        synchronized (lock) {
            this.fingerHeld = false;
            if (state == State.IDLE) {
                return;
            }
            if (state == State.AWAITING_BEGIN_ACK || state == State.MAC_FN_HOLDING) {
                idToEndImmediately = activeDictId;
                cancelAllTimersLocked();
                markIdleAndPrepareEndLocked();
            } else if (state == State.PHONE_LISTENING) {
                state = State.PHONE_FINALIZING;
                if (earlyFinal == null) shouldStopPhoneRecognizer = true;
                else {
                    finalResult = earlyFinal;
                    finalId = activeDictId;
                }
            }
        }

        if (!idToEndImmediately.isEmpty()) {
            transport.setTemporaryFnMicUnmute(false);
            transport.setPhoneRecognizerCapturing(false);
            transport.sendCommand(DICT_END_PREFIX + idToEndImmediately);
            notifyStateIdle();
            return;
        }

        if (finalResult != null) {
            transport.setPhoneRecognizerCapturing(false);
            commitPhoneRecognizedText(finalId, finalResult);
            return;
        }
        if (shouldStopPhoneRecognizer) {
            notifyUiState(true, "正在识别", livePartialTranscript.isEmpty() ? "正在整理文字..." : livePartialTranscript, "即将插入");
            speechEngine.stopListening();
            scheduler.removeCallbacks(phoneFinalizeTimeoutRunnable);
            scheduler.postDelayed(phoneFinalizeTimeoutRunnable, PHONE_FINALIZE_WAIT_MS);
        }
    }

    public void cancelHold() {
        String idToEnd = "";
        synchronized (lock) {
            fingerHeld = false;
            if (!activeDictId.isEmpty() && !endSentForActiveId) {
                idToEnd = activeDictId;
            }
            cancelAllTimersLocked();
            markIdleAndPrepareEndLocked();
        }
        speechEngine.cancel();
        transport.setTemporaryFnMicUnmute(false);
        transport.setPhoneRecognizerCapturing(false);
        if (!idToEnd.isEmpty()) {
            transport.sendCommand(DICT_END_PREFIX + idToEnd);
        }
        notifyStateIdle();
    }

    private static String mapBlockedReasonMessage(String reasonCode, boolean hadPendingText) {
        if (reasonCode == null || reasonCode.isEmpty()) {
            return hadPendingText ? DRAFT_SAVED_ON_BLOCKED_MESSAGE : BLOCKED_FOCUS_MESSAGE;
        }
        String base;
        switch (reasonCode) {
            case "ACCESS":
                base = "请在 Mac 隐私与安全性 → 辅助功能中允许 ARMux";
                break;
            case "FOCUS":
                base = "请先点一下 Mac 输入框，看到光标后再按住说话";
                break;
            case "CHANGED":
                base = "输入焦点已切换，听写已停止";
                break;
            case "SECURE":
                base = "密码框不支持听写，请用键盘输入";
                break;
            case "LOCKED":
                base = "请先解锁 Mac";
                break;
            case "WRITE":
                base = "当前输入框不支持插入听写文字";
                break;
            default:
                base = "未能开始听写，请重新点选 Mac 输入框";
                break;
        }
        return hadPendingText ? (base + " · 草稿已保留") : base;
    }

    public boolean onServerMeta(String meta) {
        if (meta == null) {
            return false;
        }
        if (meta.startsWith(DICT_REASON_PREFIX)) {
            String restReason = meta.substring(DICT_REASON_PREFIX.length()).trim();
            int rSep = restReason.indexOf(':');
            if (rSep <= 0) {
                return true;
            }
            String rid = restReason.substring(0, rSep).trim().toLowerCase();
            String code = restReason.substring(rSep + 1).trim().toUpperCase();
            synchronized (lock) {
                if (state != State.IDLE && !activeDictId.isEmpty() && activeDictId.equals(rid)) {
                    activeBlockedReason = code;
                }
            }
            return true;
        }
        if (!meta.startsWith(DICT_META_PREFIX)) {
            return false;
        }
        String rest = meta.substring(DICT_META_PREFIX.length()).trim();
        int sep = rest.indexOf(':');
        if (sep <= 0) {
            return true;
        }
        String id = rest.substring(0, sep).trim().toLowerCase();
        String tail = rest.substring(sep + 1).trim();
        int subSep = tail.indexOf(':');
        String action = (subSep >= 0 ? tail.substring(0, subSep) : tail).trim().toUpperCase();

        Context ctx;
        boolean heldSnapshot;
        State prevState;
        synchronized (lock) {
            if (activeDictId.isEmpty() || !activeDictId.equals(id)) {
                return true;
            }
            ctx = this.appContext;
            heldSnapshot = this.fingerHeld;
            prevState = this.state;
        }

        if (("FN".equals(action) || "PHONE".equals(action)) && prevState != State.AWAITING_BEGIN_ACK) return true;
        if ("FN".equals(action)) {
            scheduler.removeCallbacks(beginAckTimeoutRunnable);
            if (!heldSnapshot) {
                cancelHold();
                return true;
            }
            synchronized (lock) {
                if (!id.equals(activeDictId)) return true;
                state = State.MAC_FN_HOLDING;
            }
            transport.setTemporaryFnMicUnmute(true);
            transport.setPhoneRecognizerCapturing(false);
            scheduler.removeCallbacks(keepaliveRunnable);
            scheduler.postDelayed(keepaliveRunnable, KEEPALIVE_INTERVAL_MS);
            notifyUiState(true, "豆包输入法 Fn", "正在通过电脑豆包输入法听写...", "松开结束");
            return true;
        }

        if ("PHONE".equals(action)) {
            scheduler.removeCallbacks(beginAckTimeoutRunnable);
            transport.setTemporaryFnMicUnmute(false);
            if (!heldSnapshot) {
                cancelHold();
                return true;
            }
            boolean phoneAvailable = hasRecordAudioPermission(ctx) && speechEngine.isRecognitionAvailable(ctx);
            if (!phoneAvailable) {
                synchronized (lock) {
                    cancelAllTimersLocked();
                    markIdleAndPrepareEndLocked();
                }
                transport.setPhoneRecognizerCapturing(false);
                transport.sendCommand(DICT_END_PREFIX + id);
                notifyStateIdle();
                notifyToast(UNAVAILABLE_MESSAGE, true);
                return true;
            }

            synchronized (lock) {
                if (!id.equals(activeDictId)) return true;
                state = State.PHONE_LISTENING;
                livePartialTranscript = "";
            }
            transport.setPhoneRecognizerCapturing(true);
            boolean started = speechEngine.startListening(ctx, new SpeechEngine.Callback() {
                @Override
                public void onPartialText(String partial) {
                    synchronized (lock) {
                        if (!id.equals(activeDictId)
                                || (state != State.PHONE_LISTENING && state != State.PHONE_FINALIZING)) {
                            return;
                        }
                        livePartialTranscript = partial;
                    }
                    notifyUiState(true, "正在听写", partial, "松开输入");
                }

                @Override
                public void onFinalText(String finalText) {
                    String chosen;
                    synchronized (lock) {
                        if (!id.equals(activeDictId)
                                || (state != State.PHONE_LISTENING && state != State.PHONE_FINALIZING)) {
                            return;
                        }
                        chosen = (finalText != null && !finalText.trim().isEmpty())
                                ? finalText.trim()
                                : livePartialTranscript;
                    }
                    scheduler.removeCallbacks(phoneFinalizeTimeoutRunnable);
                    speechEngine.cancel();
                    synchronized (lock) {
                        if (!id.equals(activeDictId)) return;
                        if (fingerHeld) {
                            earlyFinal = chosen;
                            livePartialTranscript = chosen;
                            notifyUiState(true, "识别完成", chosen, "松开输入");
                            return;
                        }
                    }
                    transport.setPhoneRecognizerCapturing(false);
                    commitPhoneRecognizedText(id, chosen);
                }

                @Override
                public void onError(int errorCode, boolean unavailable) {
                    String partialFallback = "";
                    boolean wasFinalizing = false;
                    synchronized (lock) {
                        if (!id.equals(activeDictId)) return;
                        wasFinalizing = (state == State.PHONE_FINALIZING);
                        partialFallback = livePartialTranscript;
                    }
                    scheduler.removeCallbacks(phoneFinalizeTimeoutRunnable);
                    speechEngine.cancel();
                    transport.setPhoneRecognizerCapturing(false);

                    if (!unavailable && wasFinalizing && !partialFallback.isEmpty()) {
                        commitPhoneRecognizedText(id, partialFallback);
                        return;
                    }

                    synchronized (lock) {
                        if (id.equals(activeDictId)) {
                            cancelAllTimersLocked();
                            markIdleAndPrepareEndLocked();
                        }
                    }
                    transport.sendCommand(DICT_END_PREFIX + id);
                    notifyStateIdle();
                    if (unavailable) {
                        notifyToast(UNAVAILABLE_MESSAGE, true);
                    } else {
                        notifyToast("未识别到清晰语音", false);
                    }
                }
            });

            if (!started) {
                synchronized (lock) {
                    cancelAllTimersLocked();
                    markIdleAndPrepareEndLocked();
                }
                transport.setPhoneRecognizerCapturing(false);
                transport.sendCommand(DICT_END_PREFIX + id);
                notifyStateIdle();
                notifyToast(UNAVAILABLE_MESSAGE, true);
                return true;
            }

            scheduler.removeCallbacks(keepaliveRunnable);
            scheduler.postDelayed(keepaliveRunnable, KEEPALIVE_INTERVAL_MS);
            notifyUiState(true, "手机听写", "请开始说话...", "松开输入");
            return true;
        }

        if ("INSERTED".equals(action) && prevState == State.AWAITING_TEXT_ACK) {
            synchronized (lock) {
                cancelAllTimersLocked();
                pendingSentTranscript = "";
                markIdleAndPrepareEndLocked();
            }
            transport.setTemporaryFnMicUnmute(false);
            transport.setPhoneRecognizerCapturing(false);
            transport.sendCommand(DICT_END_PREFIX + id);
            notifyStateIdle();
            notifyToast(INSERTED_MESSAGE, false);
            return true;
        }

        if ("BLOCKED".equals(action)) {
            boolean hadPendingText;
            String reasonSnapshot;
            synchronized (lock) {
                if (pendingSentTranscript.isEmpty()) pendingSentTranscript = livePartialTranscript;
                hadPendingText = !pendingSentTranscript.isEmpty();
                if (hadPendingText) {
                    lastRetainedDraft = pendingSentTranscript;
                }
                reasonSnapshot = activeBlockedReason;
                cancelAllTimersLocked();
                markIdleAndPrepareEndLocked();
            }
            speechEngine.cancel();
            transport.setTemporaryFnMicUnmute(false);
            transport.setPhoneRecognizerCapturing(false);
            transport.sendCommand(DICT_END_PREFIX + id);
            notifyStateIdle();
            notifyToast(mapBlockedReasonMessage(reasonSnapshot, hadPendingText), false);
            return true;
        }

        if ("STOPPED".equals(action)) {
            synchronized (lock) {
                cancelAllTimersLocked();
                markIdleAndPrepareEndLocked();
            }
            speechEngine.cancel();
            transport.setTemporaryFnMicUnmute(false);
            transport.setPhoneRecognizerCapturing(false);
            notifyStateIdle();
            notifyToast(STOPPED_MESSAGE, false);
            return true;
        }

        return true;
    }

    private void commitPhoneRecognizedText(String id, String rawText) {
        String clean = rawText != null ? rawText.replaceAll("[\\x00-\\x1f\\x7f]", " ").trim() : "";
        if (clean.isEmpty()) {
            synchronized (lock) {
                if (id.equals(activeDictId)) {
                    cancelAllTimersLocked();
                    markIdleAndPrepareEndLocked();
                }
            }
            transport.sendCommand(DICT_END_PREFIX + id);
            notifyStateIdle();
            return;
        }

        List<String> packets = chunkDictTextCommands(id, clean);
        if (packets.isEmpty()) {
            synchronized (lock) {
                if (id.equals(activeDictId)) {
                    cancelAllTimersLocked();
                    markIdleAndPrepareEndLocked();
                }
            }
            transport.sendCommand(DICT_END_PREFIX + id);
            notifyStateIdle();
            return;
        }

        synchronized (lock) {
            if (!id.equals(activeDictId)) {
                return;
            }
            scheduler.removeCallbacks(keepaliveRunnable);
            pendingSentTranscript = clean;
            state = State.AWAITING_TEXT_ACK;
        }

        // A length prefix prevents the Mac from committing the first chunk of a long utterance.
        int totalBytes = clean.getBytes(StandardCharsets.UTF_8).length;
        boolean allSent = totalBytes <= 32768 && (packets.size() == 1
                || transport.sendCommand("DICT_SIZE:" + id + ":" + totalBytes));
        for (String pkt : packets) {
            if (!allSent) break;
            if (!transport.sendCommand(pkt)) {
                allSent = false;
                break;
            }
        }
        if (!allSent) {
            synchronized (lock) {
                lastRetainedDraft = clean;
                cancelAllTimersLocked();
                markIdleAndPrepareEndLocked();
            }
            transport.sendCommand(DICT_END_PREFIX + id);
            notifyStateIdle();
            notifyToast("文字发送中断，草稿已保留", false);
            return;
        }

        scheduler.removeCallbacks(textAckTimeoutRunnable);
        scheduler.postDelayed(textAckTimeoutRunnable, TEXT_ACK_TIMEOUT_MS);
        notifyUiState(true, "正在插入", clean, "等待电脑确认");
    }

    private void cancelAllTimersLocked() {
        scheduler.removeCallbacks(keepaliveRunnable);
        scheduler.removeCallbacks(beginAckTimeoutRunnable);
        scheduler.removeCallbacks(phoneFinalizeTimeoutRunnable);
        scheduler.removeCallbacks(textAckTimeoutRunnable);
    }

    private void markIdleAndPrepareEndLocked() {
        state = State.IDLE;
        fingerHeld = false;
        endSentForActiveId = true;
        activeDictId = "";
        earlyFinal = null;
        livePartialTranscript = "";
        pendingSentTranscript = "";
        activeBlockedReason = null;
    }

    private void notifyStateIdle() {
        notifyUiState(false, "", "", "");
    }

    private void notifyUiState(boolean active, String badge, String text, String hint) {
        UiObserver obs;
        synchronized (lock) {
            obs = this.uiObserver;
        }
        if (obs != null) {
            obs.onDictationStateChanged(active, badge, text, hint);
        }
    }

    private void notifyToast(String message, boolean openKbd) {
        UiObserver obs;
        synchronized (lock) {
            obs = this.uiObserver;
        }
        if (obs != null && message != null && !message.isEmpty()) {
            obs.onDictationToast(message, openKbd);
        }
    }
}
