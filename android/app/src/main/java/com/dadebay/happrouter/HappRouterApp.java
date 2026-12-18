package com.dadebay.happrouter;

import android.app.Application;

public final class HappRouterApp extends Application {
    @Override public void onCreate() {
        super.onCreate();
        // Set here, not in MainActivity: the VPN-only flavors never open MainActivity.
        // A provider-issued HWID typed in by the user wins over the generated one.
        String custom = new SecretPrefs(this).read(SubscriptionParser.PREF_CUSTOM_HWID);
        try { SubscriptionParser.deviceHwid = custom.isEmpty() ? SubscriptionParser.hwid(this) : custom; }
        catch (Exception ignored) { /* SHA-256 always exists; empty id only if that breaks. */ }
        Thread.UncaughtExceptionHandler previous = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((thread, error) -> {
            ErrorReport.record(this, error);
            if (previous != null) previous.uncaughtException(thread, error);
        });
    }
}
