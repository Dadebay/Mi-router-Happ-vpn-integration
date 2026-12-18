package com.dadebay.happrouter;

import android.Manifest;
import android.animation.ValueAnimator;
import android.content.Context;
import android.content.Intent;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.VpnService;
import android.os.Build;
import android.os.Bundle;
import android.text.InputType;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;

public final class PhoneVpnActivity extends AppLanguage.Screen {
    private static final int BG = Color.rgb(13, 17, 28);
    private static final int CARD = Color.rgb(23, 29, 44);
    private static final int CARD_LINE = Color.rgb(36, 44, 64);
    private static final int TEXT = Color.rgb(236, 240, 248);
    private static final int MUTED = Color.rgb(134, 145, 168);
    private static final int ACCENT = Color.rgb(84, 120, 255);
    private static final int GREEN = Color.rgb(46, 210, 140);
    private static final int AMBER = Color.rgb(240, 180, 60);
    private static final int RED = Color.rgb(240, 96, 96);
    private static final int VPN_REQUEST = 7;

    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private SecretPrefs secrets;
    private JSONArray profiles = new JSONArray();
    private Typeface regular;
    private Typeface semibold;
    private Typeface bold;
    private PowerButton power;
    private TextView statusText;
    private TextView serverText;
    private TextView messageText;
    private TextView statsText;
    private TextView logText;
    private LinearLayout logPanel;
    private final android.os.Handler ticker = new android.os.Handler(android.os.Looper.getMainLooper());
    private final Runnable logTick = new Runnable() {
        @Override public void run() {
            renderLog();
            ticker.postDelayed(this, 2000);
        }
    };
    private TextView pingButton;
    private LinearLayout serverList;
    private LinearLayout editor;
    private EditText linkInput;
    private boolean busy;
    private boolean connecting;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        regular = getResources().getFont(R.font.gilroy_regular);
        semibold = getResources().getFont(R.font.gilroy_semibold);
        bold = getResources().getFont(R.font.gilroy_bold);
        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);
        secrets = new SecretPrefs(this);
        try {
            String saved = secrets.read(PhoneVpnService.PREF_PROFILES);
            profiles = new JSONArray(saved.isEmpty() ? "[]" : saved);
            if (profiles.length() == 0) profiles = bundledServers();
            if (profiles.length() > 0 && saved.isEmpty())
                secrets.write(PhoneVpnService.PREF_PROFILES, profiles.toString());
            showBundledNames();
        } catch (Exception error) {
            ErrorReport.record(this, error);
        }
        build();
        renderProfiles();
        if (Build.VERSION.SDK_INT >= 33)
            requestPermissions(new String[] {Manifest.permission.POST_NOTIFICATIONS}, 0);
        if (PhoneVpnService.delays.isEmpty() && profiles.length() > 0) PhoneVpnService.test(this);
    }

    @Override protected void onResume() {
        super.onResume();
        PhoneVpnService.listener = () -> runOnUiThread(() -> {
            connecting = false;
            renderState();
        });
        PhoneVpnService.delayListener = () -> runOnUiThread(this::renderProfiles);
        PhoneVpnService.statsListener = () -> runOnUiThread(this::renderStats);
        if (logPanel != null && logPanel.getVisibility() == View.VISIBLE) ticker.post(logTick);
        renderState();
        renderProfiles();
    }

    @Override protected void onPause() {
        PhoneVpnService.listener = null;
        PhoneVpnService.delayListener = null;
        PhoneVpnService.statsListener = null;
        ticker.removeCallbacks(logTick);
        super.onPause();
    }

    // ---- Layout ----

    private void build() {
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setBackgroundColor(BG);
        LinearLayout page = vertical();
        page.setPadding(dp(18), dp(18), dp(18), dp(32));
        scroll.addView(page);
        setContentView(scroll);

        boolean vpnOnly = getResources().getBoolean(R.bool.vpn_only);
        LinearLayout top = row();
        TextView title = text(PhoneVpnService.title(this), 22, TEXT, bold);
        top.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        if (vpnOnly) {
            for (String code : new String[] {"tk", "ru", "en"}) {
                String name = code.equals("tk") ? "TM" : code.toUpperCase(java.util.Locale.ROOT);
                TextView chip = chip(name, code.equals(AppLanguage.current(this)));
                chip.setOnClickListener(v -> {
                    if (code.equals(AppLanguage.current(this))) return;
                    AppLanguage.select(this, code);
                    recreate();
                });
                LinearLayout.LayoutParams gap = wrap();
                gap.leftMargin = dp(6);
                top.addView(chip, gap);
            }
        } else {
            TextView back = chip("←", false);
            back.setOnClickListener(v -> finish());
            top.addView(back);
        }
        page.addView(top);

        // Hero: power button, status, chosen server.
        FrameLayout hero = new FrameLayout(this);
        power = new PowerButton(this);
        power.setOnClickListener(v -> toggle());
        FrameLayout.LayoutParams centered = new FrameLayout.LayoutParams(dp(190), dp(190), Gravity.CENTER);
        hero.addView(power, centered);
        LinearLayout.LayoutParams heroSpace = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(230));
        heroSpace.topMargin = dp(14);
        page.addView(hero, heroSpace);

        statusText = text("", 22, TEXT, bold);
        statusText.setGravity(Gravity.CENTER);
        page.addView(statusText, fill());
        serverText = text("", 14, MUTED, regular);
        serverText.setGravity(Gravity.CENTER);
        serverText.setPadding(0, dp(4), 0, 0);
        page.addView(serverText, fill());
        statsText = text("", 14, TEXT, semibold);
        statsText.setGravity(Gravity.CENTER);
        statsText.setPadding(dp(14), dp(9), dp(14), dp(9));
        statsText.setBackground(rounded(CARD, 12, CARD_LINE));
        statsText.setVisibility(View.GONE);
        LinearLayout.LayoutParams statsSpace = wrap();
        statsSpace.gravity = Gravity.CENTER_HORIZONTAL;
        statsSpace.topMargin = dp(10);
        page.addView(statsText, statsSpace);
        messageText = text("", 13, MUTED, regular);
        messageText.setGravity(Gravity.CENTER);
        messageText.setPadding(0, dp(8), 0, dp(10));
        page.addView(messageText, fill());

        // Servers header.
        LinearLayout header = row();
        header.setPadding(0, dp(8), 0, dp(10));
        header.addView(text(getString(R.string.phone_vpn_servers), 17, TEXT, bold),
                new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        pingButton = chip("⟳ " + getString(R.string.phone_vpn_ping), false);
        pingButton.setOnClickListener(v -> {
            if (PhoneVpnService.testing) return;
            PhoneVpnService.delays.clear();
            renderProfiles();
            PhoneVpnService.test(this);
        });
        header.addView(pingButton);
        page.addView(header);

        serverList = vertical();
        page.addView(serverList, fill());

        // Add servers (collapsed by default).
        TextView addToggle = chip("+ " + getString(R.string.phone_vpn_add_server), false);
        addToggle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams toggleSpace = fill();
        toggleSpace.topMargin = dp(6);
        page.addView(addToggle, toggleSpace);
        editor = vertical();
        editor.setVisibility(View.GONE);
        editor.setPadding(0, dp(10), 0, 0);
        page.addView(editor, fill());
        addToggle.setOnClickListener(v ->
                editor.setVisibility(editor.getVisibility() == View.GONE ? View.VISIBLE : View.GONE));

        linkInput = new EditText(this);
        linkInput.setHint(R.string.phone_vpn_paste_hint);
        linkInput.setHintTextColor(MUTED);
        linkInput.setTextColor(TEXT);
        linkInput.setTextSize(14);
        linkInput.setTypeface(regular);
        linkInput.setMinLines(3);
        linkInput.setGravity(Gravity.TOP);
        linkInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        linkInput.setPadding(dp(14), dp(12), dp(14), dp(12));
        linkInput.setBackground(rounded(CARD, 14, CARD_LINE));
        editor.addView(linkInput, fill());
        LinearLayout actions = row();
        actions.setPadding(0, dp(10), 0, 0);
        editor.addView(actions);
        actions.addView(button(getString(R.string.phone_vpn_add), true, this::addLinks),
                new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        if (!vpnOnly) {
            LinearLayout.LayoutParams gap = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1);
            gap.leftMargin = dp(8);
            actions.addView(button(getString(R.string.phone_vpn_from_router), false, this::addFromRouter), gap);
        }
        if (vpnOnly) {
            // The provider binds the subscription to this id; it is sent as x-hwid when fetching.
            TextView hwid = text(getString(R.string.hwid_label, SubscriptionParser.deviceHwid), 13, MUTED, regular);
            hwid.setPadding(0, dp(10), 0, 0);
            hwid.setOnClickListener(v -> editHwid(hwid));
            hwid.setOnLongClickListener(v -> {
                ((android.content.ClipboardManager) getSystemService(CLIPBOARD_SERVICE)).setPrimaryClip(
                        android.content.ClipData.newPlainText("HWID", SubscriptionParser.deviceHwid));
                show(getString(R.string.hwid_copied), GREEN);
                return true;
            });
            editor.addView(hwid, fill());
            editor.addView(text(getString(R.string.hwid_edit_hint), 12, MUTED, regular), fill());
        }
        LinearLayout.LayoutParams clearSpace = fill();
        clearSpace.topMargin = dp(8);
        editor.addView(button(getString(R.string.phone_vpn_clear), false, () -> save(new JSONArray(), 0)), clearSpace);

        // Live sing-box log (collapsed by default).
        TextView logToggle = chip("☰ " + getString(R.string.phone_vpn_log), false);
        LinearLayout.LayoutParams logSpace = fill();
        logSpace.topMargin = dp(8);
        page.addView(logToggle, logSpace);
        logPanel = vertical();
        logPanel.setVisibility(View.GONE);
        logPanel.setPadding(dp(12), dp(10), dp(12), dp(10));
        logPanel.setBackground(rounded(Color.rgb(8, 11, 18), 12, CARD_LINE));
        LinearLayout.LayoutParams panelSpace = fill();
        panelSpace.topMargin = dp(8);
        page.addView(logPanel, panelSpace);
        logText = text("", 11, MUTED, Typeface.MONOSPACE);
        logText.setTextIsSelectable(true);
        logPanel.addView(logText, fill());
        logToggle.setOnClickListener(v -> {
            boolean show = logPanel.getVisibility() == View.GONE;
            logPanel.setVisibility(show ? View.VISIBLE : View.GONE);
            ticker.removeCallbacks(logTick);
            if (show) ticker.post(logTick);
        });
    }

    /** Last lines of the sing-box log, newest at the bottom; secrets never reach it (info level). */
    private void renderLog() {
        java.io.File file = PhoneVpnService.logFile(this);
        String body;
        try (java.io.RandomAccessFile in = new java.io.RandomAccessFile(file, "r")) {
            long start = Math.max(0, in.length() - 16_000);
            byte[] data = new byte[(int) (in.length() - start)];
            in.seek(start);
            in.readFully(data);
            String[] lines = new String(data, java.nio.charset.StandardCharsets.UTF_8).split("\\R");
            StringBuilder out = new StringBuilder();
            // Drop the first (maybe cut) line, keep the last 120.
            for (int i = Math.max(start > 0 ? 1 : 0, lines.length - 120); i < lines.length; i++)
                out.append(lines[i].replaceAll("\\u001B\\[[0-9;]*m", "")).append('\n');
            body = out.toString().trim();
        } catch (Exception missing) {
            body = "";
        }
        logText.setText(body.isEmpty() ? "—" : body);
    }

    private void renderStats() {
        String state = PhoneVpnService.state;
        boolean on = state != null && state.isEmpty();
        statsText.setVisibility(on ? View.VISIBLE : View.GONE);
        if (on) statsText.setText(PhoneVpnService.statsText(this));
    }

    private void renderProfiles() {
        if (serverList == null) return;
        serverList.removeAllViews();
        String selected = secrets.read(PhoneVpnService.PREF_SELECTED);
        boolean found = selected.isEmpty();
        for (int i = 0; i < profiles.length(); i++)
            found |= profiles.optJSONObject(i).optString("tag").equals(selected);
        if (!found) selected = "";

        Integer best = null;
        for (Integer value : PhoneVpnService.delays.values())
            if (value != null && value >= 0 && (best == null || value < best)) best = value;
        serverList.addView(serverRow(getString(R.string.phone_vpn_auto), "", "AUTO", best, selected.isEmpty()));
        java.util.List<JSONObject> items = new java.util.ArrayList<>();
        for (int i = 0; i < profiles.length(); i++) items.add(profiles.optJSONObject(i));
        // Servers that did not answer go last; not while testing, so rows do not jump under a finger.
        if (!PhoneVpnService.testing) items.sort(java.util.Comparator.comparing(item -> {
            Integer delay = PhoneVpnService.delays.get(item.optString("tag"));
            return delay != null && delay < 0;
        }));
        for (JSONObject item : items) {
            String tag = item.optString("tag");
            serverList.addView(serverRow(tag, tag, badge(item.optString("type")),
                    PhoneVpnService.delays.get(tag), tag.equals(selected)));
        }
        pingButton.setAlpha(PhoneVpnService.testing ? 0.5f : 1f);
        serverText.setText(selected.isEmpty() ? getString(R.string.phone_vpn_auto) : selected);
    }

    private View serverRow(String name, String tag, String badge, Integer delay, boolean selected) {
        LinearLayout item = row();
        item.setPadding(dp(14), dp(13), dp(14), dp(13));
        item.setBackground(rounded(CARD, 14, selected ? ACCENT : CARD_LINE));
        LinearLayout.LayoutParams space = fill();
        space.bottomMargin = dp(8);
        item.setLayoutParams(space);

        TextView type = text(badge, 10, selected ? Color.WHITE : MUTED, bold);
        type.setGravity(Gravity.CENTER);
        type.setPadding(dp(7), dp(4), dp(7), dp(4));
        type.setBackground(rounded(selected ? ACCENT : CARD_LINE, 8, null));
        item.addView(type, new LinearLayout.LayoutParams(dp(50), ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout names = vertical();
        names.setPadding(dp(12), 0, dp(8), 0);
        TextView label = text(name, 15, TEXT, selected ? semibold : regular);
        label.setSingleLine(true);
        label.setEllipsize(TextUtils.TruncateAt.END);
        names.addView(label);
        String reason = tag.isEmpty() ? null : PhoneVpnService.delayErrors.get(tag);
        if (reason != null && delay != null && delay < 0) {
            TextView why = text(reason, 11, MUTED, regular);
            why.setMaxLines(2);
            why.setEllipsize(TextUtils.TruncateAt.END);
            names.addView(why);
        }
        item.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));

        String ms;
        int color;
        if (delay == null) {
            ms = PhoneVpnService.testing ? "…" : "";
            color = MUTED;
        } else if (delay < 0) {
            ms = getString(R.string.phone_vpn_timeout);
            color = RED;
        } else {
            ms = delay + " ms";
            color = delay < 300 ? GREEN : delay < 800 ? AMBER : RED;
        }
        item.addView(text(ms, 14, color, semibold));

        item.setOnClickListener(v -> choose(tag));
        return item;
    }

    private static String badge(String type) {
        switch (type) {
            case "hysteria2": return "HY2";
            case "shadowsocks": return "SS";
            default: return type.toUpperCase(java.util.Locale.ROOT);
        }
    }

    private void choose(String tag) {
        try {
            secrets.write(PhoneVpnService.PREF_SELECTED, tag);
            renderProfiles();
            if (PhoneVpnService.state != null && PhoneVpnService.state.isEmpty()) startVpn(); // reload
        } catch (Exception error) {
            show(UiError.message(this, error), RED);
        }
    }

    private void renderState() {
        String state = PhoneVpnService.state;
        boolean on = state != null && state.isEmpty();
        statusText.setText(on ? R.string.phone_vpn_on
                : connecting ? R.string.phone_vpn_connecting : R.string.phone_vpn_off);
        statusText.setTextColor(on ? GREEN : TEXT);
        power.setState(on ? PowerButton.ON : connecting ? PowerButton.CONNECTING : PowerButton.OFF);
        renderStats();
        if (state != null && !state.isEmpty()) {
            show(state, RED);
            PhoneVpnService.state = null; // Show an error once.
        }
    }

    // ---- Actions ----

    private void toggle() {
        String state = PhoneVpnService.state;
        if (state != null && state.isEmpty()) {
            PhoneVpnService.stop(this);
            return;
        }
        if (connecting) return;
        if (profiles.length() == 0) {
            show(getString(R.string.phone_vpn_empty), RED);
            return;
        }
        Intent permission = VpnService.prepare(this);
        if (permission != null) startActivityForResult(permission, VPN_REQUEST);
        else startVpn();
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != VPN_REQUEST) return;
        if (result == RESULT_OK) startVpn();
        else show(getString(R.string.phone_vpn_permission), RED);
    }

    private void startVpn() {
        connecting = true;
        show("", MUTED);
        renderState();
        startForegroundService(new Intent(this, PhoneVpnService.class));
    }

    private void addLinks() {
        String input = linkInput.getText().toString();
        background(() -> PhoneProfiles.parseInput(input, SubscriptionParser::fetchHttps, crypt5Keys()), added -> {
            linkInput.setText("");
            merge(added);
        });
    }

    private void addFromRouter() {
        background(() -> {
            try (RouterSsh ssh = new RouterSsh(this, new DeviceIdentity(this))) {
                return PhoneProfiles.fromRouter(ssh.exec(PhoneProfiles.ROUTER_COMMAND, 30));
            }
        }, this::merge);
    }

    private void merge(JSONArray added) {
        try {
            JSONArray next = new JSONArray(profiles.toString());
            for (int i = 0; i < added.length(); i++) PhoneProfiles.add(next, added.getJSONObject(i));
            save(next, added.length());
        } catch (Exception error) {
            show(UiError.message(this, error), RED);
        }
    }

    private void save(JSONArray next, int added) {
        try {
            secrets.write(PhoneVpnService.PREF_PROFILES, next.length() == 0 ? "" : next.toString());
            if (next.length() == 0) secrets.write(PhoneVpnService.PREF_SELECTED, "");
            profiles = next;
            renderProfiles();
            show(added > 0 ? getString(R.string.phone_vpn_added, added) : "", GREEN);
            if (added > 0) PhoneVpnService.test(this);
        } catch (Exception error) {
            ErrorReport.record(this, error);
            show(UiError.message(this, error), RED);
        }
    }

    private void editHwid(TextView label) {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setText(secrets.read(SubscriptionParser.PREF_CUSTOM_HWID));
        input.setHint(SubscriptionParser.deviceHwid);
        new android.app.AlertDialog.Builder(this).setTitle("HWID").setMessage(R.string.hwid_edit_hint)
                .setView(input)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(android.R.string.ok, (dialog, which) -> {
                    try {
                        String custom = SubscriptionParser.checkHwid(input.getText().toString());
                        secrets.write(SubscriptionParser.PREF_CUSTOM_HWID, custom);
                        SubscriptionParser.deviceHwid = custom.isEmpty() ? SubscriptionParser.hwid(this) : custom;
                        label.setText(getString(R.string.hwid_label, SubscriptionParser.deviceHwid));
                        show(getString(R.string.hwid_saved), GREEN);
                    } catch (IllegalArgumentException invalid) {
                        show(getString(R.string.hwid_invalid), RED);
                    } catch (Exception error) {
                        ErrorReport.record(this, error);
                        show(UiError.message(this, error), RED);
                    }
                }).show();
    }

    /** Happ crypt5 RSA keys copied in by build-apk.sh; null (crypt5 unsupported) when absent. */
    private JSONObject crypt5Keys() {
        try { return new JSONObject(asset("crypt5-keys.json")); }
        catch (Exception missing) { return null; }
    }

    // InputStream.readAllBytes is API 33+; this app runs on 26+.
    private String asset(String name) throws java.io.IOException {
        try (java.io.InputStream input = getAssets().open(name);
             java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream()) {
            byte[] buffer = new byte[8192];
            for (int n; (n = input.read(buffer)) != -1; ) out.write(buffer, 0, n);
            return out.toString("UTF-8");
        }
    }

    /** Router servers baked in at build time (vpn flavor only; file is absent otherwise). */
    private JSONArray bundledServers() {
        try {
            return PhoneProfiles.fromRouter(asset("router_servers.txt"));
        } catch (Exception missing) {
            return new JSONArray();
        }
    }

    private void showBundledNames() throws Exception {
        java.util.Map<String, String> names;
        try { names = PhoneProfiles.routerNames(asset("router_servers.txt")); }
        catch (java.io.IOException notBundled) { return; }
        JSONArray renamed = PhoneProfiles.rename(profiles, names);
        if (renamed.toString().equals(profiles.toString())) return;
        String selected = secrets.read(PhoneVpnService.PREF_SELECTED);
        for (int i = 0; i < profiles.length(); i++)
            if (profiles.getJSONObject(i).getString("tag").equals(selected))
                secrets.write(PhoneVpnService.PREF_SELECTED, renamed.getJSONObject(i).getString("tag"));
        profiles = renamed;
        secrets.write(PhoneVpnService.PREF_PROFILES, profiles.toString());
        PhoneVpnService.delays.clear(); // Keyed by the old names.
    }

    private <T> void background(Callable<T> task, Consumer<T> success) {
        if (busy) return;
        busy = true;
        worker.execute(() -> {
            try {
                T value = task.call();
                runOnUiThread(() -> {
                    busy = false;
                    success.accept(value);
                });
            } catch (Exception error) {
                ErrorReport.record(this, error);
                runOnUiThread(() -> {
                    busy = false;
                    show(UiError.message(this, error), RED);
                });
            }
        });
    }

    private void show(String value, int color) {
        messageText.setText(value);
        messageText.setTextColor(color);
    }

    // ---- Views ----

    /** Round connect button: ring + power glyph, colour by state, pulses while connecting. */
    private static final class PowerButton extends View {
        static final int OFF = 0, CONNECTING = 1, ON = 2;
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF arc = new RectF();
        private int state = OFF;
        private float pulse;
        private ValueAnimator animator;

        PowerButton(Context context) {
            super(context);
            setClickable(true);
            setContentDescription("VPN");
        }

        void setState(int value) {
            if (state == value) return;
            state = value;
            if (state == CONNECTING) {
                animator = ValueAnimator.ofFloat(0f, 1f);
                animator.setDuration(1100);
                animator.setRepeatCount(ValueAnimator.INFINITE);
                animator.addUpdateListener(a -> {
                    pulse = (float) a.getAnimatedValue();
                    invalidate();
                });
                animator.start();
            } else if (animator != null) {
                animator.cancel();
                animator = null;
                pulse = 0;
            }
            invalidate();
        }

        @Override protected void onDetachedFromWindow() {
            if (animator != null) animator.cancel();
            super.onDetachedFromWindow();
        }

        @Override protected void onDraw(Canvas canvas) {
            float cx = getWidth() / 2f, cy = getHeight() / 2f, r = Math.min(cx, cy);
            int color = state == ON ? GREEN : state == CONNECTING ? AMBER : ACCENT;
            paint.setStyle(Paint.Style.FILL);
            // Glow ring (grows while connecting).
            paint.setColor(color);
            paint.setAlpha(state == CONNECTING ? (int) (70 * (1 - pulse)) : 40);
            canvas.drawCircle(cx, cy, r * (state == CONNECTING ? 0.78f + 0.22f * pulse : 0.98f), paint);
            paint.setAlpha(255);
            paint.setColor(state == OFF ? CARD : color);
            canvas.drawCircle(cx, cy, r * 0.74f, paint);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(r * 0.03f);
            paint.setColor(color);
            canvas.drawCircle(cx, cy, r * 0.74f, paint);
            // Power glyph.
            paint.setColor(state == OFF ? color : Color.WHITE);
            paint.setStrokeWidth(r * 0.075f);
            paint.setStrokeCap(Paint.Cap.ROUND);
            float g = r * 0.26f;
            arc.set(cx - g, cy - g, cx + g, cy + g);
            canvas.drawArc(arc, -60, 300, false, paint);
            canvas.drawLine(cx, cy - g * 1.25f, cx, cy - g * 0.15f, paint);
        }
    }

    private TextView chip(String label, boolean active) {
        TextView view = text(label, 13, active ? Color.WHITE : TEXT, semibold);
        view.setGravity(Gravity.CENTER);
        view.setPadding(dp(12), dp(8), dp(12), dp(8));
        view.setBackground(rounded(active ? ACCENT : CARD, 10, active ? null : CARD_LINE));
        return view;
    }

    private LinearLayout vertical() {
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        return layout;
    }

    private LinearLayout row() {
        LinearLayout layout = new LinearLayout(this);
        layout.setGravity(Gravity.CENTER_VERTICAL);
        return layout;
    }

    private LinearLayout.LayoutParams fill() {
        return new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
    }

    private LinearLayout.LayoutParams wrap() {
        return new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
    }

    private TextView text(String value, int size, int color, Typeface face) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        view.setTextColor(color);
        view.setTypeface(face);
        return view;
    }

    private Button button(String label, boolean prominent, Runnable action) {
        Button button = new Button(this);
        button.setAllCaps(false);
        button.setText(label);
        button.setTextSize(14);
        button.setTypeface(semibold);
        button.setTextColor(prominent ? Color.WHITE : TEXT);
        button.setMinHeight(dp(46));
        button.setBackground(rounded(prominent ? ACCENT : CARD, 12, prominent ? null : CARD_LINE));
        button.setOnClickListener(view -> action.run());
        return button;
    }

    private GradientDrawable rounded(int fill, int radius, Integer border) {
        GradientDrawable drawable = new GradientDrawable();
        drawable.setColor(fill);
        drawable.setCornerRadius(dp(radius));
        if (border != null) drawable.setStroke(dp(1), border);
        return drawable;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    @Override protected void onDestroy() {
        worker.shutdownNow();
        super.onDestroy();
    }
}
