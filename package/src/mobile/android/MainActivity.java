package dev.electrobun.mobile;

import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.webkit.*;
import android.util.Log;
import android.view.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import org.json.JSONObject;

public final class MainActivity extends Activity {
    private WebView surface;
    private static final String ENTRY = "https://appassets.androidplatform.net/";
    private static synchronized native byte[] dispatch(byte[] message);
    private static final boolean nativeMain;
    static {
        boolean loaded = false;
        try {
            System.loadLibrary("electrobun_mobile");
            loaded = true;
        } catch (UnsatisfiedLinkError missing) {
            // Spark apps do not include a separate native main process.
        }
        nativeMain = loaded;
    }
    // Only the bundled page can execute scripts. The packager forbids remote
    // scripts and subframes, and the host denies every document navigation.
    private final class Host {
        private final SharedPreferences files = getSharedPreferences("spark-files", MODE_PRIVATE);
        @JavascriptInterface public boolean hasNative() { return nativeMain; }
        @JavascriptInterface public String request(String message) {
            if (!nativeMain || message == null || message.indexOf(0) != -1) return null;
            byte[] data = message.getBytes(StandardCharsets.UTF_8);
            if (data.length > 65536) return null;
            byte[] response = dispatch(data);
            return response == null ? null : new String(response, StandardCharsets.UTF_8);
        }
        @JavascriptInterface public String snapshot() {
            return new JSONObject(files.getAll()).toString();
        }
        @JavascriptInterface public boolean store(String name, String value) {
            if (name == null || name.isEmpty() || name.length() > 4096) return false;
            SharedPreferences.Editor editor = files.edit();
            if (value == null) editor.remove(name);
            else editor.putString(name, value);
            editor.apply();
            return true;
        }
        @JavascriptInterface public void share(String text) {
            if (text == null || text.length() > 65536) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (!isFinishing() && !isDestroyed()) {
                        Intent share = new Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text);
                        startActivity(Intent.createChooser(share, null));
                    }
                }
            });
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        surface = new WebView(this);
        android.widget.FrameLayout frame = new android.widget.FrameLayout(this);
        frame.addView(surface);
        setContentView(frame);
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            frame.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
                @Override public WindowInsets onApplyWindowInsets(View view, WindowInsets insets) {
                    android.graphics.Insets edges = insets.getInsets(WindowInsets.Type.systemBars() |
                        WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                    view.setPadding(edges.left, edges.top, edges.right, edges.bottom);
                    return WindowInsets.CONSUMED;
                }
            });
        }
        WebSettings settings = surface.getSettings();
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setJavaScriptEnabled(true);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        surface.addJavascriptInterface(new Host(), "SparkHost");
        surface.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return true;
            }
            @Override public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                if (request.isForMainFrame() || !"https".equals(request.getUrl().getScheme()))
                    return new WebResourceResponse("text/plain", "utf-8", new ByteArrayInputStream(new byte[0]));
                return null;
            }
        });
        surface.setWebChromeClient(new WebChromeClient() {
            @Override public boolean onConsoleMessage(ConsoleMessage message) {
                if ("Spark ready".equals(message.message())) Log.i("ElectrobunSpark", "Spark ready");
                return true;
            }
        });
        try (InputStream source = getAssets().open("index.html");
             ByteArrayOutputStream output = new ByteArrayOutputStream()) {
            byte[] chunk = new byte[16384];
            for (int n; (n = source.read(chunk)) != -1;) output.write(chunk, 0, n);
            surface.loadDataWithBaseURL(ENTRY, output.toString(StandardCharsets.UTF_8.name()), "text/html", "UTF-8", null);
        } catch (IOException e) {
            throw new IllegalStateException("Missing Spark application", e);
        }
    }
    @Override protected void onResume() {
        super.onResume();
        surface.onResume();
        surface.evaluateJavascript("window.__sparkLifecycle?.(false)", null);
    }
    @Override protected void onPause() {
        surface.evaluateJavascript("window.__sparkLifecycle?.(true)", null);
        surface.onPause();
        super.onPause();
    }
    @Override protected void onDestroy() {
        surface.removeJavascriptInterface("SparkHost");
        ((android.view.ViewGroup) surface.getParent()).removeView(surface);
        surface.destroy();
        super.onDestroy();
    }
}
