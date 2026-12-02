package app.mineta;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Browser;

import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;

import org.libsdl.app.SDLActivity;

/**
 * The app's Android entry point. SDL's own Java files stay untouched: whatever
 * Android-specific the app needs lives here, and the C side
 * (src/android_helpers.c) calls these static methods over JNI.
 */
public class MinetaActivity extends SDLActivity {

    /**
     * Opens a link in the app that claims it (Google Maps for directions).
     * SDL_OpenURL opens every link in a new task, which left a window behind
     * each time.
     */
    public static boolean openUrl(String url) {
        try {
            Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            i.putExtra(Browser.EXTRA_APPLICATION_ID, getContext().getPackageName());
            getContext().startActivity(i);
            return true;
        } catch (Exception ex) {
            return false;
        }
    }

    /** Android's share sheet with a line of text. */
    public static boolean shareText(final String title, final String text) {
        final Activity a = (Activity) getContext();
        a.runOnUiThread(new Runnable() {
            @Override
            public void run() {
                try {
                    Intent i = new Intent(Intent.ACTION_SEND);
                    i.setType("text/plain");
                    i.putExtra(Intent.EXTRA_SUBJECT, title);
                    i.putExtra(Intent.EXTRA_TEXT, text);
                    a.startActivity(Intent.createChooser(i, title));
                } catch (Exception ex) {
                    // nothing to share with
                }
            }
        });
        return true;
    }

    // --- HTTPS --------------------------------------------------------------
    // Runs on its own thread and writes the body to a file; the C side polls
    // the result (httpState). Android's certificate store is used. A request
    // with a body file is a form POST (Overpass), without one a GET.

    private static final int HTTP_SLOTS = 5;
    private static final int MAX_RESPONSE = 64 << 20;
    private static final int[] httpStates = new int[HTTP_SLOTS];
    private static final int[] httpStatuses = new int[HTTP_SLOTS];

    private static final int STATE_PENDING = 1;
    private static final int STATE_OK = 2;
    private static final int STATE_FAILED = 3;

    public static synchronized int httpState(int slot) {
        return httpStates[slot];
    }

    public static synchronized int httpStatus(int slot) {
        return httpStatuses[slot];
    }

    private static synchronized void httpFinish(int slot, int state, int status) {
        httpStates[slot] = state;
        httpStatuses[slot] = status;
    }

    public static void httpClear(int slot) {
        httpFinish(slot, 0, 0);
    }

    public static void httpStart(final int slot, final String url, final String userAgent, final String path,
                                 final String bodyPath, final int timeoutMs) {
        httpFinish(slot, STATE_PENDING, 0);
        new Thread(new Runnable() {
            @Override
            public void run() {
                HttpURLConnection c = null;
                try {
                    c = (HttpURLConnection) new URL(url).openConnection();
                    c.setConnectTimeout(timeoutMs);
                    c.setReadTimeout(timeoutMs);
                    c.setRequestProperty("User-Agent", userAgent);
                    if (bodyPath.length() > 0) {
                        byte[] body = readFile(bodyPath);
                        c.setRequestMethod("POST");
                        c.setDoOutput(true);
                        c.setRequestProperty("Content-Type", "application/x-www-form-urlencoded");
                        c.setFixedLengthStreamingMode(body.length);
                        try (OutputStream out = c.getOutputStream()) {
                            out.write(body);
                        }
                    }
                    int status = c.getResponseCode();
                    File tmp = new File(path + ".part");
                    long total = 0;
                    try (InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
                         OutputStream out = new BufferedOutputStream(new FileOutputStream(tmp))) {
                        if (in != null) {
                            byte[] buf = new byte[65536];
                            int n;
                            while ((n = in.read(buf)) > 0) {
                                total += n;
                                if (total > MAX_RESPONSE) throw new java.io.IOException("too large");
                                out.write(buf, 0, n);
                            }
                        }
                    }
                    if (!tmp.renameTo(new File(path))) throw new java.io.IOException("rename");
                    httpFinish(slot, STATE_OK, status);
                } catch (Exception ex) {
                    // The exception as Java gives it, for the API log.
                    try (OutputStream out = new FileOutputStream(path + ".err")) {
                        out.write(ex.toString().getBytes("UTF-8"));
                    } catch (Exception ignored) {
                    }
                    httpFinish(slot, STATE_FAILED, 0);
                } finally {
                    if (c != null) c.disconnect();
                }
            }
        }).start();
    }

    private static byte[] readFile(String path) throws java.io.IOException {
        File f = new File(path);
        byte[] data = new byte[(int) f.length()];
        try (InputStream in = new java.io.FileInputStream(f)) {
            int off = 0;
            while (off < data.length) {
                int n = in.read(data, off, data.length - off);
                if (n < 0) break;
                off += n;
            }
        }
        return data;
    }

    // --- Position ------------------------------------------------------------
    // Watched continuously while the app is in front, like the web version's
    // watchPosition: high accuracy, a fix up to 15 seconds old is taken at once.
    // The C side polls the latest fix (watchState).

    private static final int REQUEST_LOCATION = 7301;
    private static final long MAX_AGE_MS = 15000;
    /** A network fix only replaces a GPS fix once the GPS one is this old. */
    private static final long GPS_PREFERRED_MS = 20000;

    private static final int WATCH_OFF = 0;
    private static final int WATCH_WAITING = 1;
    private static final int WATCH_FIX = 2;
    private static final int WATCH_DENIED = 3;

    private static volatile int watchState = WATCH_OFF;
    private static volatile double watchLat = 0;
    private static volatile double watchLng = 0;
    private static Location last;
    private static boolean wanted = false;
    private static LocationManager manager;

    private static final LocationListener listener = new LocationListener() {
        @Override
        public void onLocationChanged(Location l) {
            consider(l);
        }

        // Abstract before API 29.
        @Override
        public void onStatusChanged(String provider, int status, Bundle extras) {
        }

        @Override
        public void onProviderEnabled(String provider) {
        }

        @Override
        public void onProviderDisabled(String provider) {
        }
    };

    public static int watchState() {
        return watchState;
    }

    public static double watchLat() {
        return watchLat;
    }

    public static double watchLng() {
        return watchLng;
    }

    /** Starts watching the position. The first time, the system asks for permission. */
    public static void watchStart() {
        wanted = true;
        if (watchState == WATCH_OFF) watchState = WATCH_WAITING;
        final Activity a = (Activity) getContext();
        a.runOnUiThread(new Runnable() {
            @Override
            public void run() {
                boolean granted = a.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
                        || a.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED;
                if (granted) {
                    listen(a);
                } else {
                    a.requestPermissions(new String[] {
                            Manifest.permission.ACCESS_FINE_LOCATION,
                            Manifest.permission.ACCESS_COARSE_LOCATION
                    }, REQUEST_LOCATION);
                }
            }
        });
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode != REQUEST_LOCATION) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults);
            return;
        }
        boolean granted = false;
        for (int r : grantResults) {
            if (r == PackageManager.PERMISSION_GRANTED) granted = true;
        }
        if (granted) {
            listen(this);
        } else {
            watchState = WATCH_DENIED;
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (wanted && watchState != WATCH_DENIED) watchStart();
    }

    @Override
    protected void onPause() {
        stopListening();
        super.onPause();
    }

    /** Called once the permission is known to be granted. */
    @SuppressWarnings("MissingPermission")
    private static void listen(Activity a) {
        stopListening();
        manager = (LocationManager) a.getSystemService(Context.LOCATION_SERVICE);
        try {
            for (String p : new String[] { LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER }) {
                if (!manager.isProviderEnabled(p)) continue;
                Location known = manager.getLastKnownLocation(p);
                if (known != null && SystemClock.elapsedRealtime() - known.getElapsedRealtimeNanos() / 1000000L <= MAX_AGE_MS) {
                    consider(known);
                }
                manager.requestLocationUpdates(p, 0, 0, listener, Looper.getMainLooper());
            }
        } catch (Exception ex) {
            stopListening();
        }
    }

    private static synchronized void consider(Location l) {
        if (l == null) return;
        if (last != null && !LocationManager.GPS_PROVIDER.equals(l.getProvider())
                && LocationManager.GPS_PROVIDER.equals(last.getProvider())) {
            long age = (l.getElapsedRealtimeNanos() - last.getElapsedRealtimeNanos()) / 1000000L;
            if (age < GPS_PREFERRED_MS) return;
        }
        last = l;
        watchLat = l.getLatitude();
        watchLng = l.getLongitude();
        watchState = WATCH_FIX;
    }

    private static void stopListening() {
        if (manager != null) {
            try {
                manager.removeUpdates(listener);
            } catch (Exception ex) {
                // the permission may have been taken back meanwhile
            }
        }
    }
}
