package io.github.debloatgtv.glass;

import android.content.ComponentName;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.service.notification.NotificationListenerService;

import java.util.ArrayList;
import java.util.List;

/**
 * Lets Android show Glass which app is playing (media sessions) for the now-playing
 * widget; it does nothing with notifications. Turned on by `gtv glass`.
 *
 * It also keeps the TV's processor awake while anything is playing, so a TV that
 * would otherwise fall asleep (and drop Bluetooth speakers and soundbars) keeps the
 * music going. The screen is not kept on. The lock is released when playback stops.
 */
public class MediaListener extends NotificationListenerService {

    private static final long LOCK_MS = 60 * 60 * 1000L;       // re-armed while still playing
    private static final long RENEW_MS = 50 * 60 * 1000L;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final List<MediaController> watched = new ArrayList<>();
    private PowerManager.WakeLock lock;
    private MediaSessionManager sessions;

    private final MediaController.Callback callback = new MediaController.Callback() {
        @Override public void onPlaybackStateChanged(PlaybackState state) { update(); }
        @Override public void onSessionDestroyed() { ui.post(MediaListener.this::refresh); }
    };

    private final MediaSessionManager.OnActiveSessionsChangedListener changed = this::watch;
    private final Runnable renew = this::update;

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        sessions = (MediaSessionManager) getSystemService(MEDIA_SESSION_SERVICE);
        try {
            sessions.addOnActiveSessionsChangedListener(changed, new ComponentName(this, MediaListener.class), ui);
            refresh();
        } catch (SecurityException | NullPointerException e) {
            sessions = null; // media access not granted
        }
    }

    @Override
    public void onListenerDisconnected() {
        stopWatching();
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        stopWatching();
        super.onDestroy();
    }

    private void refresh() {
        if (sessions == null) return;
        try {
            watch(sessions.getActiveSessions(new ComponentName(this, MediaListener.class)));
        } catch (SecurityException ignored) {
            // access taken away
        }
    }

    private void watch(List<MediaController> list) {
        for (MediaController c : watched) c.unregisterCallback(callback);
        watched.clear();
        if (list != null) {
            for (MediaController c : list) {
                c.registerCallback(callback, ui);
                watched.add(c);
            }
        }
        update();
    }

    private void stopWatching() {
        if (sessions != null) {
            try { sessions.removeOnActiveSessionsChangedListener(changed); } catch (RuntimeException ignored) {}
        }
        for (MediaController c : watched) c.unregisterCallback(callback);
        watched.clear();
        release();
    }

    /** Hold the wake lock while any session is playing, release it otherwise. */
    private void update() {
        for (MediaController c : watched) {
            PlaybackState s = c.getPlaybackState();
            if (s != null && s.getState() == PlaybackState.STATE_PLAYING) {
                hold();
                return;
            }
        }
        release();
    }

    private void hold() {
        if (lock == null) {
            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
            lock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "glass:music");
            lock.setReferenceCounted(false);
        }
        lock.acquire(LOCK_MS);
        ui.removeCallbacks(renew);
        ui.postDelayed(renew, RENEW_MS);
    }

    private void release() {
        ui.removeCallbacks(renew);
        if (lock != null && lock.isHeld()) lock.release();
    }
}
