package dev.electrobun.mobile;

import android.app.Activity;
import android.os.Bundle;
import android.webkit.*;
import android.util.Log;
import java.io.*;
import java.nio.charset.StandardCharsets;

public final class MainActivity extends Activity {
    private WebView surface;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        surface = new WebView(this);
        setContentView(surface);
        WebSettings settings = surface.getSettings();
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setBlockNetworkLoads(true);
        settings.setJavaScriptEnabled(true);
        surface.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return true;
            }
        });
        surface.setWebChromeClient(new WebChromeClient() {
            @Override public boolean onConsoleMessage(ConsoleMessage message) {
                Log.i("ElectrobunSpark", message.message());
                return true;
            }
        });
        try (InputStream source = getAssets().open("index.html");
             ByteArrayOutputStream output = new ByteArrayOutputStream()) {
            byte[] chunk = new byte[16384];
            for (int n; (n = source.read(chunk)) != -1;) output.write(chunk, 0, n);
            surface.loadDataWithBaseURL("https://appassets.androidplatform.net/",
                output.toString(StandardCharsets.UTF_8.name()), "text/html", "UTF-8", null);
        } catch (IOException e) {
            throw new IllegalStateException("Missing Spark application", e);
        }
    }
    @Override protected void onResume() { super.onResume(); surface.onResume(); }
    @Override protected void onPause() { surface.onPause(); super.onPause(); }
    @Override protected void onDestroy() {
        ((android.view.ViewGroup) surface.getParent()).removeView(surface);
        surface.destroy();
        super.onDestroy();
    }
}
