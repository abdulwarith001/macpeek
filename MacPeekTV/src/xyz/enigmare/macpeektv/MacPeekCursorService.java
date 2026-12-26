package xyz.enigmare.macpeektv;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import android.util.DisplayMetrics;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.ByteArrayOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class MacPeekCursorService extends AccessibilityService {
    public static final int SERVER_PORT = 8125;
    private static final String PREFS_NAME = "macpeek_tv_prefs";
    private static final String KEY_PIN = "pairing_pin";
    private static final long AUTO_HIDE_DELAY_MS = 6000L;

    private static volatile MacPeekCursorService activeInstance;
    private static volatile boolean serverRunning;
    private static volatile String lastError;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService clientPool = Executors.newCachedThreadPool();

    private WindowManager windowManager;
    private CursorOverlayView cursorView;
    private WindowManager.LayoutParams cursorParams;

    private int screenWidth = 1920;
    private int screenHeight = 1080;
    private float cursorX = 960f;
    private float cursorY = 540f;
    private boolean cursorVisible = false;

    private volatile boolean stopping = false;
    private ServerSocket serverSocket;
    private Thread acceptThread;

    private final Runnable autoHideRunnable = this::hideCursorOnMain;

    public static MacPeekCursorService getActiveInstance() {
        return activeInstance;
    }

    public static boolean isServerRunning() {
        return serverRunning;
    }

    public static String getLastError() {
        return lastError;
    }

    public static String getOrCreatePin(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        String existing = prefs.getString(KEY_PIN, null);
        if (existing != null && existing.length() == 4) {
            return existing;
        }
        return rotatePin(context);
    }

    public static String rotatePin(Context context) {
        int code = 1000 + new SecureRandom().nextInt(9000);
        String pin = String.valueOf(code);
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        prefs.edit().putString(KEY_PIN, pin).apply();
        return pin;
    }

    @Override
    protected void onServiceConnected() {
        super.onServiceConnected();
        activeInstance = this;
        lastError = null;
        stopping = false;
        getOrCreatePin(this);
        updateScreenBounds();
        cursorX = screenWidth / 2f;
        cursorY = screenHeight / 2f;
        attachOverlayOnMain();
        startServer();
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
        // Focus is queried directly on demand when text/backspace commands arrive.
    }

    @Override
    public void onInterrupt() {
        // Nothing ongoing to interrupt.
    }

    @Override
    public void onDestroy() {
        stopping = true;
        serverRunning = false;
        activeInstance = null;
        mainHandler.removeCallbacks(autoHideRunnable);
        closeServerSocket();
        clientPool.shutdownNow();
        detachOverlayOnMain();
        super.onDestroy();
    }

    public void showAndCenterCursor() {
        mainHandler.post(() -> {
            updateScreenBounds();
            cursorX = screenWidth / 2f;
            cursorY = screenHeight / 2f;
            showCursorOnMain();
            applyCursorPositionOnMain();
            scheduleAutoHide();
        });
    }

    private void updateScreenBounds() {
        WindowManager wm = (WindowManager) getSystemService(WINDOW_SERVICE);
        if (wm == null) {
            return;
        }
        DisplayMetrics dm = new DisplayMetrics();
        wm.getDefaultDisplay().getRealMetrics(dm);
        if (dm.widthPixels > 0 && dm.heightPixels > 0) {
            screenWidth = dm.widthPixels;
            screenHeight = dm.heightPixels;
        }
    }

    private void attachOverlayOnMain() {
        try {
            windowManager = (WindowManager) getSystemService(WINDOW_SERVICE);
            if (windowManager == null) {
                lastError = "WindowManager unavailable.";
                return;
            }
            if (cursorView != null) {
                return;
            }
            cursorView = new CursorOverlayView(this);
            cursorView.setVisibility(View.GONE);
            cursorParams = new WindowManager.LayoutParams(
                    cursorView.getCursorWidthPx(),
                    cursorView.getCursorHeightPx(),
                    WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                            | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                            | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                            | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                    PixelFormat.TRANSLUCENT
            );
            cursorParams.gravity = Gravity.TOP | Gravity.START;
            cursorParams.x = Math.round(cursorX) - CursorOverlayView.TIP_OFFSET_PX;
            cursorParams.y = Math.round(cursorY) - CursorOverlayView.TIP_OFFSET_PX;
            windowManager.addView(cursorView, cursorParams);
        } catch (Throwable t) {
            lastError = "Overlay failed: " + t.getMessage();
        }
    }

    private void detachOverlayOnMain() {
        if (windowManager != null && cursorView != null) {
            try {
                windowManager.removeView(cursorView);
            } catch (Throwable ignored) {
            }
        }
        cursorView = null;
        cursorVisible = false;
    }

    private void showCursorOnMain() {
        if (cursorView == null) {
            attachOverlayOnMain();
        }
        if (cursorView != null && !cursorVisible) {
            cursorView.setVisibility(View.VISIBLE);
            cursorVisible = true;
        }
    }

    private void hideCursorOnMain() {
        if (cursorView != null && cursorVisible) {
            cursorView.setVisibility(View.GONE);
            cursorVisible = false;
        }
    }

    private void applyCursorPositionOnMain() {
        if (windowManager == null || cursorView == null || cursorParams == null) {
            return;
        }
        cursorParams.x = Math.round(cursorX) - CursorOverlayView.TIP_OFFSET_PX;
        cursorParams.y = Math.round(cursorY) - CursorOverlayView.TIP_OFFSET_PX;
        try {
            windowManager.updateViewLayout(cursorView, cursorParams);
        } catch (Throwable t) {
            lastError = "Cursor update failed: " + t.getMessage();
        }
    }

    private void scheduleAutoHide() {
        mainHandler.removeCallbacks(autoHideRunnable);
        mainHandler.postDelayed(autoHideRunnable, AUTO_HIDE_DELAY_MS);
    }

    private void moveRelative(float dx, float dy) {
        mainHandler.post(() -> {
            cursorX = clamp(cursorX + dx, 0f, Math.max(0f, screenWidth - 1f));
            cursorY = clamp(cursorY + dy, 0f, Math.max(0f, screenHeight - 1f));
            showCursorOnMain();
            applyCursorPositionOnMain();
            scheduleAutoHide();
        });
    }

    private void moveAbsolute(float x, float y) {
        mainHandler.post(() -> {
            cursorX = clamp(x, 0f, Math.max(0f, screenWidth - 1f));
            cursorY = clamp(y, 0f, Math.max(0f, screenHeight - 1f));
            showCursorOnMain();
            applyCursorPositionOnMain();
            scheduleAutoHide();
        });
    }

    private boolean performTap(long durationMs) {
        final float x;
        final float y;
        synchronized (this) {
            x = clamp(cursorX, 1f, Math.max(1f, screenWidth - 2f));
            y = clamp(cursorY, 1f, Math.max(1f, screenHeight - 2f));
        }
        Path path = new Path();
        path.moveTo(x, y);
        GestureDescription.StrokeDescription stroke =
                new GestureDescription.StrokeDescription(path, 0, durationMs);
        GestureDescription gesture = new GestureDescription.Builder()
                .addStroke(stroke)
                .build();
        mainHandler.post(() -> {
            showCursorOnMain();
            scheduleAutoHide();
        });
        return dispatchGesture(gesture, null, null);
    }

    private boolean performScroll(float dx, float dy) {
        float startX = clamp(cursorX, 40f, Math.max(40f, screenWidth - 40f));
        float startY = clamp(cursorY, 80f, Math.max(80f, screenHeight - 80f));
        float endX = clamp(startX + dx, 20f, Math.max(20f, screenWidth - 20f));
        float endY = clamp(startY + dy, 20f, Math.max(20f, screenHeight - 20f));
        if (Math.abs(endX - startX) < 2f && Math.abs(endY - startY) < 2f) {
            return false;
        }
        Path path = new Path();
        path.moveTo(startX, startY);
        path.lineTo(endX, endY);
        GestureDescription.StrokeDescription stroke =
                new GestureDescription.StrokeDescription(path, 0, 180);
        GestureDescription gesture = new GestureDescription.Builder()
                .addStroke(stroke)
                .build();
        mainHandler.post(this::scheduleAutoHide);
        return dispatchGesture(gesture, null, null);
    }

    private AccessibilityNodeInfo findEditableFocus() {
        AccessibilityNodeInfo focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        if (focused != null && focused.isEditable()) {
            return focused;
        }
        AccessibilityNodeInfo root = getRootInActiveWindow();
        if (root == null) {
            return focused;
        }
        return findEditableRecursive(root);
    }

    private AccessibilityNodeInfo findEditableRecursive(AccessibilityNodeInfo node) {
        if (node == null) {
            return null;
        }
        if (node.isEditable() && node.isFocused()) {
            return node;
        }
        int count = node.getChildCount();
        for (int i = 0; i < count; i++) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child == null) {
                continue;
            }
            AccessibilityNodeInfo found = findEditableRecursive(child);
            if (found != null) {
                return found;
            }
        }
        return null;
    }

    private String setTextOnFocused(String value, boolean replace) {
        AccessibilityNodeInfo node = findEditableFocus();
        if (node == null) {
            return "No editable text box is currently focused on the TV.";
        }
        String finalText = value;
        if (!replace) {
            boolean showingHint = false;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                showingHint = node.isShowingHintText();
            }
            CharSequence existing = showingHint ? "" : node.getText();
            finalText = (existing == null ? "" : existing.toString()) + value;
        }
        Bundle args = new Bundle();
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, finalText);
        boolean ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args);
        return ok ? null : "The focused TV app blocked direct text entry.";
    }

    private String backspaceOnFocused() {
        AccessibilityNodeInfo node = findEditableFocus();
        if (node == null) {
            return "No editable text box is currently focused on the TV.";
        }
        boolean showingHint = false;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            showingHint = node.isShowingHintText();
        }
        CharSequence existing = showingHint ? "" : node.getText();
        String current = existing == null ? "" : existing.toString();
        if (current.isEmpty()) {
            return null;
        }
        String updated = current.substring(0, current.length() - 1);
        Bundle args = new Bundle();
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated);
        boolean ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args);
        return ok ? null : "The focused TV app blocked backspace.";
    }

    private void startServer() {
        closeServerSocket();
        acceptThread = new Thread(() -> {
            try {
                ServerSocket ss = new ServerSocket();
                ss.setReuseAddress(true);
                ss.bind(new InetSocketAddress(SERVER_PORT));
                serverSocket = ss;
                serverRunning = true;
                while (!stopping && !ss.isClosed()) {
                    Socket socket = ss.accept();
                    socket.setTcpNoDelay(true);
                    clientPool.execute(() -> handleClient(socket));
                }
            } catch (Throwable t) {
                if (!stopping) {
                    lastError = "Server error: " + t.getMessage();
                }
            } finally {
                serverRunning = false;
            }
        }, "MacPeekTV-Server");
        acceptThread.setDaemon(true);
        acceptThread.start();
    }

    private void closeServerSocket() {
        ServerSocket ss = serverSocket;
        serverSocket = null;
        if (ss != null) {
            try {
                ss.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private void handleClient(Socket socket) {
        boolean authenticated = false;
        try (BufferedReader reader = new BufferedReader(
                     new InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8));
             BufferedWriter writer = new BufferedWriter(
                     new OutputStreamWriter(socket.getOutputStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) {
                String trimmed = line.trim();
                if (trimmed.isEmpty()) {
                    continue;
                }
                JSONObject req;
                try {
                    req = new JSONObject(trimmed);
                } catch (Throwable e) {
                    sendJson(writer, errorJson("Invalid JSON"));
                    continue;
                }
                String cmd = req.optString("cmd", "");
                if ("auth".equals(cmd)) {
                    String expected = getOrCreatePin(this);
                    String supplied = req.optString("pin", "").trim();
                    if (expected.equals(supplied)) {
                        authenticated = true;
                        JSONObject ok = new JSONObject();
                        ok.put("ok", true);
                        ok.put("width", screenWidth);
                        ok.put("height", screenHeight);
                        ok.put("version", 1);
                        sendJson(writer, ok);
                    } else {
                        sendJson(writer, errorJson("Wrong PIN"));
                    }
                    continue;
                }
                if ("ping".equals(cmd)) {
                    JSONObject ok = new JSONObject();
                    ok.put("ok", true);
                    ok.put("authRequired", true);
                    ok.put("width", screenWidth);
                    ok.put("height", screenHeight);
                    sendJson(writer, ok);
                    continue;
                }
                if (!authenticated) {
                    sendJson(writer, errorJson("PIN required"));
                    continue;
                }
                handleAuthenticatedCommand(cmd, req, writer);
            }
        } catch (Throwable ignored) {
        } finally {
            try {
                socket.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private void handleAuthenticatedCommand(String cmd, JSONObject req, BufferedWriter writer) {
        try {
            switch (cmd) {
                case "move": {
                    float dx = (float) req.optDouble("dx", 0.0);
                    float dy = (float) req.optDouble("dy", 0.0);
                    moveRelative(dx, dy);
                    break;
                }
                case "pos": {
                    float x = (float) req.optDouble("x", cursorX);
                    float y = (float) req.optDouble("y", cursorY);
                    moveAbsolute(x, y);
                    break;
                }
                case "show": {
                    mainHandler.post(() -> {
                        showCursorOnMain();
                        applyCursorPositionOnMain();
                        scheduleAutoHide();
                    });
                    break;
                }
                case "hide": {
                    mainHandler.post(() -> {
                        mainHandler.removeCallbacks(autoHideRunnable);
                        hideCursorOnMain();
                    });
                    break;
                }
                case "click": {
                    boolean dispatched = performTap(45);
                    if (!dispatched) {
                        sendJson(writer, errorJson("Click gesture rejected by Android."));
                    }
                    break;
                }
                case "longClick": {
                    boolean dispatched = performTap(650);
                    if (!dispatched) {
                        sendJson(writer, errorJson("Long-click gesture rejected by Android."));
                    }
                    break;
                }
                case "scroll": {
                    float dx = (float) req.optDouble("dx", 0.0);
                    float dy = (float) req.optDouble("dy", 0.0);
                    performScroll(dx, dy);
                    break;
                }
                case "text": {
                    String value = req.optString("value", "");
                    boolean replace = "replace".equals(req.optString("mode", "append"));
                    String err = setTextOnFocused(value, replace);
                    JSONObject reply = new JSONObject();
                    reply.put("ok", err == null);
                    reply.put("action", "text");
                    if (err != null) {
                        reply.put("error", err);
                    }
                    sendJson(writer, reply);
                    break;
                }
                case "backspace": {
                    String err = backspaceOnFocused();
                    JSONObject reply = new JSONObject();
                    reply.put("ok", err == null);
                    reply.put("action", "backspace");
                    if (err != null) {
                        reply.put("error", err);
                    }
                    sendJson(writer, reply);
                    break;
                }
                case "global": {
                    String action = req.optString("action", "");
                    if ("back".equals(action)) {
                        performGlobalAction(GLOBAL_ACTION_BACK);
                    } else if ("home".equals(action)) {
                        performGlobalAction(GLOBAL_ACTION_HOME);
                    } else if ("recents".equals(action)) {
                        performGlobalAction(GLOBAL_ACTION_RECENTS);
                    }
                    break;
                }
                case "apps": {
                    JSONArray list = buildInstalledAppsJson();
                    JSONObject reply = new JSONObject();
                    reply.put("ok", true);
                    reply.put("action", "apps");
                    reply.put("apps", list);
                    sendJson(writer, reply);
                    break;
                }
                case "launch": {
                    String pkg = req.optString("pkg", "").trim();
                    boolean launched = launchPackage(pkg);
                    JSONObject reply = new JSONObject();
                    reply.put("ok", launched);
                    reply.put("action", "launch");
                    if (!launched) {
                        reply.put("error", "Could not launch " + pkg);
                    }
                    sendJson(writer, reply);
                    break;
                }
                default:
                    sendJson(writer, errorJson("Unknown command: " + cmd));
            }
        } catch (Throwable t) {
            try {
                sendJson(writer, errorJson(t.getMessage() == null ? "Command failed" : t.getMessage()));
            } catch (Throwable ignored) {
            }
        }
    }

    private JSONArray buildInstalledAppsJson() {
        PackageManager pm = getPackageManager();
        Map<String, ResolveInfo> byPkg = new LinkedHashMap<>();

        String[] categories = new String[]{
                Intent.CATEGORY_LEANBACK_LAUNCHER,
                Intent.CATEGORY_LAUNCHER
        };
        for (String cat : categories) {
            Intent query = new Intent(Intent.ACTION_MAIN);
            query.addCategory(cat);
            List<ResolveInfo> resolved = pm.queryIntentActivities(query, 0);
            for (ResolveInfo info : resolved) {
                if (info.activityInfo == null) {
                    continue;
                }
                String pkg = info.activityInfo.packageName;
                if (pkg == null || pkg.isEmpty() || byPkg.containsKey(pkg)) {
                    continue;
                }
                byPkg.put(pkg, info);
            }
        }

        List<JSONObject> items = new ArrayList<>();
        for (Map.Entry<String, ResolveInfo> entry : byPkg.entrySet()) {
            String pkg = entry.getKey();
            ResolveInfo info = entry.getValue();
            try {
                CharSequence labelSeq = info.loadLabel(pm);
                String name = labelSeq == null ? pkg : labelSeq.toString();
                String ver = "";
                try {
                    PackageInfo pi = pm.getPackageInfo(pkg, 0);
                    if (pi.versionName != null) {
                        ver = pi.versionName;
                    }
                } catch (Throwable ignored) {
                }
                String iconB64 = encodeIconBase64(info.loadIcon(pm));
                JSONObject obj = new JSONObject();
                obj.put("name", name);
                obj.put("pkg", pkg);
                obj.put("ver", ver);
                obj.put("icon", iconB64);
                items.add(obj);
            } catch (Throwable ignored) {
            }
        }

        Collections.sort(items, (a, b) ->
                a.optString("name", "").compareToIgnoreCase(b.optString("name", "")));

        JSONArray array = new JSONArray();
        for (JSONObject item : items) {
            array.put(item);
        }
        return array;
    }

    private String encodeIconBase64(Drawable drawable) {
        if (drawable == null) {
            return "";
        }
        try {
            int size = 96;
            Bitmap bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
            Canvas canvas = new Canvas(bitmap);
            drawable.setBounds(0, 0, size, size);
            drawable.draw(canvas);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            bitmap.compress(Bitmap.CompressFormat.PNG, 90, out);
            bitmap.recycle();
            return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP);
        } catch (Throwable ignored) {
            return "";
        }
    }

    private boolean launchPackage(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        try {
            PackageManager pm = getPackageManager();
            Intent intent = pm.getLeanbackLaunchIntentForPackage(pkg);
            if (intent == null) {
                intent = pm.getLaunchIntentForPackage(pkg);
            }
            if (intent == null) {
                return false;
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
            startActivity(intent);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static JSONObject errorJson(String message) {
        JSONObject obj = new JSONObject();
        try {
            obj.put("ok", false);
            obj.put("error", message);
        } catch (Throwable ignored) {
        }
        return obj;
    }

    private static void sendJson(BufferedWriter writer, JSONObject obj) throws Exception {
        synchronized (writer) {
            writer.write(obj.toString());
            writer.write('\n');
            writer.flush();
        }
    }

    private static float clamp(float value, float min, float max) {
        return Math.max(min, Math.min(max, value));
    }
}
