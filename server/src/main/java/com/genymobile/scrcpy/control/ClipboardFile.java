package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.wrappers.ClipboardManager;

import android.content.ClipData;
import android.content.ClipDescription;
import android.net.Uri;
import android.webkit.MimeTypeMap;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Copy the content of the clipboard when it is not text (e.g. "Copy photo" in Google Photos), so
 * that the client can pull it.
 * <p>
 * Reading the primary clip grants the right to read its URI to the shell, but this process cannot
 * open it (it is not a real app). The "content" command can, through the external content provider
 * API.
 */
public final class ClipboardFile {

    public static final String DIR = "/data/local/tmp/scrcpy-clip";
    private static final Pattern DISPLAY_NAME = Pattern.compile("_display_name=(.*?)(, \\w+=|$)");

    private ClipboardFile() {
        // not instantiable
    }

    public static void copy(ClipboardManager clipboardManager, DeviceMessageSender sender) {
        ClipData clip = clipboardManager.getPrimaryClip();
        if (clip == null || clip.getItemCount() == 0) {
            return;
        }
        Uri uri = clip.getItemAt(0).getUri();
        if (uri == null) {
            return;
        }
        ClipDescription description = clip.getDescription();
        String mime = description.getMimeTypeCount() > 0 ? description.getMimeType(0) : "application/octet-stream";
        new Thread(() -> copy(uri.toString(), mime, sender), "clipboard-file").start();
    }

    private static synchronized void copy(String uri, String mime, DeviceMessageSender sender) {
        try {
            File dir = new File(DIR);
            File[] old = dir.listFiles();
            if (old != null) {
                for (File file : old) {
                    file.delete();
                }
            }
            dir.mkdirs();

            String name = queryDisplayName(uri);
            if (name == null || name.isEmpty()) {
                String extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime);
                name = extension != null ? "Clipboard." + extension : "Clipboard";
            }
            name = name.replace('/', '_').replace('\t', ' ').replace('\n', ' ');

            File out = new File(dir, name);
            Process process = new ProcessBuilder("content", "read", "--uri", uri)
                    .redirectOutput(out)
                    .redirectError(new File("/dev/null"))
                    .start();
            if (process.waitFor() != 0 || out.length() == 0) {
                Ln.w("Could not copy the clipboard content: " + uri);
                out.delete();
                return;
            }
            sender.send(DeviceMessage.createClipboardFile(out.getPath() + "\t" + name + "\t" + mime));
        } catch (Exception e) {
            Ln.w("Could not copy the clipboard content", e);
        }
    }

    private static String queryDisplayName(String uri) {
        try {
            Process process = new ProcessBuilder("content", "query", "--uri", uri, "--projection", "_display_name")
                    .redirectError(new File("/dev/null"))
                    .start();
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    Matcher matcher = DISPLAY_NAME.matcher(line);
                    if (matcher.find()) {
                        String name = matcher.group(1).trim();
                        return "NULL".equals(name) ? null : name;
                    }
                }
            }
            process.waitFor();
        } catch (Exception e) {
            Ln.w("Could not query the name of " + uri, e);
        }
        return null;
    }
}
