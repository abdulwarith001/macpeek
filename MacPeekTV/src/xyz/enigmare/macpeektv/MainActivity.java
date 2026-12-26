package xyz.enigmare.macpeektv;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.StateListDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Collections;

public final class MainActivity extends Activity {
    private TextView ipValue;
    private TextView pinValue;
    private TextView overlayStatus;
    private TextView accessibilityStatus;
    private TextView autoHealStatus;
    private TextView errorText;
    private final Handler uiHandler = new Handler(Looper.getMainLooper());

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        ensureAccessibilityEnabledIfPermitted();
        setContentView(buildUi());
    }

    @Override
    protected void onResume() {
        super.onResume();
        ensureAccessibilityEnabledIfPermitted();
        refreshStatus();
        uiHandler.postDelayed(this::refreshStatus, 500);
    }

    private ScrollView buildUi() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(Color.parseColor("#0F1115"));

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(36), dp(28), dp(36), dp(28));
        scroll.addView(root, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        TextView title = makeText("MacPeek TV Cursor", 28, Color.WHITE, true);
        root.addView(title);

        TextView subtitle = makeText(
                "High-contrast red 60 fps cursor & direct keyboard input for MacPeek on your iPhone.",
                14,
                Color.parseColor("#9BA3B0"),
                false
        );
        subtitle.setPadding(0, dp(6), 0, dp(18));
        root.addView(subtitle);

        // Status card
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(20), dp(18), dp(20), dp(18));
        GradientDrawable cardBg = new GradientDrawable();
        cardBg.setColor(Color.parseColor("#181C24"));
        cardBg.setCornerRadius(dp(16));
        cardBg.setStroke(dp(1), Color.parseColor("#2A303C"));
        card.setBackground(cardBg);

        ipValue = makeText("TV IP: Checking…", 16, Color.WHITE, false);
        pinValue = makeText("PIN: ----", 30, Color.parseColor("#FF4545"), true);
        pinValue.setTypeface(Typeface.MONOSPACE, Typeface.BOLD);
        pinValue.setPadding(0, dp(6), 0, dp(10));

        overlayStatus = makeText("Overlay: Built-in Accessibility Overlay (no extra toggle needed)", 14, Color.parseColor("#4ADE80"), false);
        accessibilityStatus = makeText("Accessibility Service: Checking…", 15, Color.WHITE, false);
        accessibilityStatus.setPadding(0, dp(4), 0, 0);

        autoHealStatus = makeText("Auto-Reconnect: Checking…", 14, Color.WHITE, false);
        autoHealStatus.setPadding(0, dp(4), 0, 0);

        errorText = makeText("", 13, Color.parseColor("#FFB74D"), false);
        errorText.setPadding(0, dp(8), 0, 0);

        card.addView(ipValue);
        card.addView(pinValue);
        card.addView(overlayStatus);
        card.addView(accessibilityStatus);
        card.addView(autoHealStatus);
        card.addView(errorText);
        root.addView(card, margins(0, 0, 0, dp(18)));

        Button appInfoBtn = makeButton("1. Unlock Restricted Setting (App Info → ⋮)", "#252B36", "#FF3B3B");
        appInfoBtn.setOnClickListener(v -> openAppInfoSettings());
        root.addView(appInfoBtn, margins(0, 0, 0, dp(12)));

        Button accBtn = makeButton("2. Enable MacPeekTV Accessibility", "#252B36", "#FF3B3B");
        accBtn.setOnClickListener(v -> openAccessibilitySettings());
        root.addView(accBtn, margins(0, 0, 0, dp(12)));

        Button aboutBtn = makeButton("Open About TV (Tap Build 7×)", "#1E232D", "#60A5FA");
        aboutBtn.setOnClickListener(v -> openSettingsAction(Settings.ACTION_DEVICE_INFO_SETTINGS, "About"));
        root.addView(aboutBtn, margins(0, 0, 0, dp(10)));

        Button devBtn = makeButton("Open Developer Options", "#1E232D", "#60A5FA");
        devBtn.setOnClickListener(v -> openSettingsAction(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS, "Developer Options"));
        root.addView(devBtn, margins(0, 0, 0, dp(12)));

        Button testBtn = makeButton("3. Test Red Cursor", "#B91C1C", "#FFFFFF");
        testBtn.setOnClickListener(v -> {
            MacPeekCursorService svc = MacPeekCursorService.getActiveInstance();
            if (svc == null) {
                Toast.makeText(this, "Complete Steps 1 & 2 first.", Toast.LENGTH_LONG).show();
            } else {
                svc.showAndCenterCursor();
                Toast.makeText(this, "Red arrow shown at center for 6 seconds.", Toast.LENGTH_SHORT).show();
            }
        });
        root.addView(testBtn, margins(0, 0, 0, dp(12)));

        Button rotatePinBtn = makeButton("Generate New Pairing PIN", "#1E232D", "#93C5FD");
        rotatePinBtn.setOnClickListener(v -> {
            MacPeekCursorService.rotatePin(this);
            refreshStatus();
        });
        root.addView(rotatePinBtn, margins(0, 0, 0, dp(8)));

        TextView note = makeText(
                "Tip: In Step 1, open the 3-dot menu (⋮) in the top-right corner and tap Allow restricted settings. Then do Step 2.",
                12,
                Color.parseColor("#8A94A6"),
                false
        );
        note.setPadding(0, dp(8), 0, 0);
        root.addView(note);

        appInfoBtn.requestFocus();
        return scroll;
    }

    private void refreshStatus() {
        String ip = findLocalIpv4();
        ipValue.setText("TV Address: " + (ip != null ? ip + ":" + MacPeekCursorService.SERVER_PORT : "Not connected to Wi-Fi"));
        pinValue.setText("PIN: " + MacPeekCursorService.getOrCreatePin(this));

        boolean running = MacPeekCursorService.getActiveInstance() != null;
        boolean listening = MacPeekCursorService.isServerRunning();
        if (running && listening) {
            accessibilityStatus.setText("Accessibility Service: Running (port " + MacPeekCursorService.SERVER_PORT + ")");
            accessibilityStatus.setTextColor(Color.parseColor("#4ADE80"));
        } else if (running) {
            accessibilityStatus.setText("Accessibility Service: Connected (starting server…)");
            accessibilityStatus.setTextColor(Color.parseColor("#FBBF24"));
        } else {
            accessibilityStatus.setText("Accessibility Service: Off — do Steps 1 & 2 below");
            accessibilityStatus.setTextColor(Color.parseColor("#F87171"));
        }

        boolean canHeal = checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS)
                == PackageManager.PERMISSION_GRANTED;
        autoHealStatus.setText("Auto-Heal on Wake: " + (canHeal ? "Enabled" : "Not granted"));
        autoHealStatus.setTextColor(canHeal ? Color.parseColor("#4ADE80") : Color.parseColor("#9BA3B0"));

        String err = MacPeekCursorService.getLastError();
        errorText.setText(err != null ? err : "");
    }

    private void ensureAccessibilityEnabledIfPermitted() {
        if (checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS)
                != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        try {
            String shortName = getPackageName() + "/.MacPeekCursorService";
            String fullName = getPackageName() + "/" + MacPeekCursorService.class.getName();
            String current = Settings.Secure.getString(
                    getContentResolver(),
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            );
            if (current != null && (current.contains(shortName) || current.contains(fullName))) {
                Settings.Secure.putInt(getContentResolver(), Settings.Secure.ACCESSIBILITY_ENABLED, 1);
                return;
            }
            String updated = (current == null || current.trim().isEmpty())
                    ? shortName
                    : current + ":" + shortName;
            Settings.Secure.putString(
                    getContentResolver(),
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                    updated
            );
            Settings.Secure.putInt(getContentResolver(), Settings.Secure.ACCESSIBILITY_ENABLED, 1);
        } catch (Throwable ignored) {
        }
    }

    private void openAppInfoSettings() {
        try {
            Intent intent = new Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:" + getPackageName())
            );
            startActivity(intent);
        } catch (Throwable t) {
            Toast.makeText(this, "TV blocked App Info: " + t.getMessage(), Toast.LENGTH_LONG).show();
        }
    }

    private void openAccessibilitySettings() {
        openSettingsAction(Settings.ACTION_ACCESSIBILITY_SETTINGS, "Accessibility");
    }

    private void openSettingsAction(String action, String label) {
        try {
            startActivity(new Intent(action));
        } catch (Throwable t) {
            Toast.makeText(this, "TV blocked " + label + " settings: " + t.getMessage(), Toast.LENGTH_LONG).show();
        }
    }

    private String findLocalIpv4() {
        try {
            for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!nif.isUp() || nif.isLoopback()) {
                    continue;
                }
                for (InetAddress addr : Collections.list(nif.getInetAddresses())) {
                    if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                        return addr.getHostAddress();
                    }
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private TextView makeText(String text, float sp, int color, boolean bold) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        tv.setTextColor(color);
        if (bold) {
            tv.setTypeface(Typeface.DEFAULT_BOLD);
        }
        return tv;
    }

    private Button makeButton(String label, String bgHex, String focusBorderHex) {
        Button btn = new Button(this);
        btn.setText(label);
        btn.setAllCaps(false);
        btn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        btn.setTextColor(Color.WHITE);
        btn.setGravity(Gravity.CENTER_VERTICAL | Gravity.START);
        btn.setPadding(dp(20), dp(14), dp(20), dp(14));
        btn.setFocusable(true);
        btn.setFocusableInTouchMode(false);

        GradientDrawable normal = new GradientDrawable();
        normal.setColor(Color.parseColor(bgHex));
        normal.setCornerRadius(dp(12));
        normal.setStroke(dp(1), Color.parseColor("#353C4A"));

        GradientDrawable focused = new GradientDrawable();
        focused.setColor(Color.parseColor(bgHex));
        focused.setCornerRadius(dp(12));
        focused.setStroke(dp(3), Color.parseColor(focusBorderHex));

        StateListDrawable states = new StateListDrawable();
        states.addState(new int[]{android.R.attr.state_focused}, focused);
        states.addState(new int[]{android.R.attr.state_pressed}, focused);
        states.addState(new int[]{}, normal);
        btn.setBackground(states);
        btn.setTextColor(ColorStateList.valueOf(Color.WHITE));
        return btn;
    }

    private LinearLayout.LayoutParams margins(int left, int top, int right, int bottom) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
        );
        lp.setMargins(left, top, right, bottom);
        return lp;
    }

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP,
                value,
                getResources().getDisplayMetrics()
        ));
    }
}
