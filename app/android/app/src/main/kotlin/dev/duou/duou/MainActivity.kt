package dev.duou.duou

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.media.AudioAttributes
import android.net.Uri
import android.content.pm.PackageManager
import android.os.Build
import android.provider.ContactsContract.CommonDataKinds.Phone as P
import android.telephony.SmsManager
import android.content.Intent
import android.provider.AlarmClock
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

private const val PERMISSIONS = 7

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        chimeChannel()
        MethodChannel(engine.dartExecutor.binaryMessenger, "duou/phone").setMethodCallHandler { call, result ->
            val args = call.arguments as Map<*, *>
            if (args["action"] == "send_sms") return@setMethodCallHandler sendSms(args, result) // may wait for a permission
            try {
                result.success(run(call.arguments as Map<*, *>))
            } catch (e: ActivityNotFoundException) {
                result.error("unsupported", "The phone's clock app doesn't support that.", null)
            } catch (e: IllegalArgumentException) {
                result.error("bad_input", e.message, null)
            }
        }
    }

    /** The server picks one per notification by the Sounds setting; Android fixes a channel's sound when it's first made. */
    private fun chimeChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val chime = NotificationChannel("duou", "Duou", NotificationManager.IMPORTANCE_HIGH)
        chime.setSound(Uri.parse("android.resource://$packageName/${R.raw.duou_chime}"),
            AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).build())
        val quiet = NotificationChannel("duou_quiet", "Duou (silent)", NotificationManager.IMPORTANCE_HIGH)
        quiet.setSound(null, null)
        getSystemService(NotificationManager::class.java).createNotificationChannels(listOf(chime, quiet))
    }

    private var permissionWaiter: ((Boolean) -> Unit)? = null

    private fun withPermissions(perms: Array<String>, then: (Boolean) -> Unit) {
        val missing = perms.filter { Build.VERSION.SDK_INT >= 23 && checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) return then(true)
        permissionWaiter = then
        requestPermissions(missing.toTypedArray(), PERMISSIONS)
    }

    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, perms, results)
        if (code != PERMISSIONS) return
        permissionWaiter?.invoke(results.isNotEmpty() && results.all { it == PackageManager.PERMISSION_GRANTED })
        permissionWaiter = null
    }

    /** Texts a contact (by name, as saved) or a number. Says only the contact's name back, never the number. */
    private fun sendSms(a: Map<*, *>, result: MethodChannel.Result) {
        val to = (a["to"] as? String)?.trim().orEmpty()
        val text = (a["text"] as? String)?.trim().orEmpty()
        if (to.isEmpty() || text.isEmpty()) return result.error("bad_input", "to and text are required", null)
        val isNumber = Regex("^[+\\d][\\d\\s()-]{4,}$").matches(to)
        val perms = if (isNumber) arrayOf(Manifest.permission.SEND_SMS) else arrayOf(Manifest.permission.SEND_SMS, Manifest.permission.READ_CONTACTS)
        withPermissions(perms) { granted ->
            if (!granted) {
                if (isNumber) return@withPermissions result.success(composeSms(to, text))
                return@withPermissions result.error("denied", "Duou isn't allowed to send texts or read contacts. The user can allow both in the phone's settings for Duou.", null)
            }
            val (name, number) = if (isNumber) Pair(to, to) else {
                val found = findContact(to)
                val exact = found.filter { it.first.equals(to, ignoreCase = true) }.ifEmpty { found }
                val names = exact.map { it.first }.distinct()
                when {
                    exact.isEmpty() -> return@withPermissions result.error("no_contact", "No contact matches \"$to\". Ask the user how it's saved.", null)
                    names.size > 1 -> return@withPermissions result.error("ambiguous", "Several contacts match: ${names.take(8).joinToString(", ")}. Ask which one.", null)
                    else -> exact.first()
                }
            }
            try {
                val sms = if (Build.VERSION.SDK_INT >= 31) getSystemService(SmsManager::class.java) else @Suppress("DEPRECATION") SmsManager.getDefault()
                sms.sendMultipartTextMessage(number, null, sms.divideMessage(text), null, null)
                result.success("Text sent to $name.")
            } catch (e: Exception) {
                // Dual-SIM phones with no default SIM, or MIUI blocking it: let the messages app do it.
                result.success(composeSms(number, text, name))
            }
        }
    }

    private fun composeSms(number: String, text: String, name: String = number): String {
        startActivity(Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:" + Uri.encode(number))).putExtra("sms_body", text).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return "Couldn't send it directly, so I opened the messages app with the text to $name filled in. The user has to tap send."
    }

    /** Contacts whose name matches, as (name, number); a contact's mobile number comes first. */
    private fun findContact(query: String): List<Pair<String, String>> {
        val out = mutableListOf<Triple<String, String, Boolean>>()
        contentResolver.query(Uri.withAppendedPath(P.CONTENT_FILTER_URI, Uri.encode(query)), arrayOf(P.DISPLAY_NAME, P.NUMBER, P.TYPE), null, null, null)?.use { c ->
            while (c.moveToNext()) out += Triple(c.getString(0) ?: continue, c.getString(1) ?: continue, c.getInt(2) == P.TYPE_MOBILE)
        }
        return out.sortedByDescending { it.third }.distinctBy { it.first }.map { it.first to it.second }
    }

    /** Does one phone tool call and says what happened, for Claude to read. */
    private fun run(a: Map<*, *>): String {
        fun int(k: String) = (a[k] as? Number)?.toInt()
        val label = (a["label"] as? String)?.takeIf { it.isNotBlank() }
        val hour = int("hour")
        val minute = int("minute")
        when (a["action"]) {
            "open_app" -> return openApp(a["app"] as? String ?: "")
            "open_url" -> {
                val url = a["url"] as? String ?: ""
                require(url.startsWith("https://") || url.startsWith("http://")) { "Only web links open" }
                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return "Opened."
            }
            "set_alarm" -> {
                require(hour in 0..23 && minute in 0..59) { "hour 0-23 and minute 0-59 are required" }
                val days = (a["days"] as? List<*>)?.mapNotNull { (it as? Number)?.toInt() }?.filter { it in 1..7 }
                clock(Intent(AlarmClock.ACTION_SET_ALARM)
                    .putExtra(AlarmClock.EXTRA_HOUR, hour!!).putExtra(AlarmClock.EXTRA_MINUTES, minute!!)
                    .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
                    .apply { label?.let { putExtra(AlarmClock.EXTRA_MESSAGE, it) } }
                    .apply { if (!days.isNullOrEmpty()) putExtra(AlarmClock.EXTRA_DAYS, ArrayList(days)) })
                return "Alarm set for %02d:%02d.".format(hour, minute)
            }
            "dismiss_alarm" -> {
                val i = Intent(AlarmClock.ACTION_DISMISS_ALARM)
                when {
                    label != null -> i.putExtra(AlarmClock.EXTRA_ALARM_SEARCH_MODE, AlarmClock.ALARM_SEARCH_MODE_LABEL).putExtra(AlarmClock.EXTRA_MESSAGE, label)
                    hour != null && minute != null -> i.putExtra(AlarmClock.EXTRA_ALARM_SEARCH_MODE, AlarmClock.ALARM_SEARCH_MODE_TIME)
                        .putExtra(AlarmClock.EXTRA_HOUR, hour).putExtra(AlarmClock.EXTRA_MINUTES, minute)
                    else -> i.putExtra(AlarmClock.EXTRA_ALARM_SEARCH_MODE, AlarmClock.ALARM_SEARCH_MODE_ALL)
                }
                clock(i)
                return "Asked the clock app to turn it off; it may ask the user to confirm."
            }
            "show_alarms" -> clock(Intent(AlarmClock.ACTION_SHOW_ALARMS))
            "set_timer" -> {
                val seconds = int("seconds")
                require(seconds in 1..86400) { "seconds must be 1 to 86400" }
                clock(Intent(AlarmClock.ACTION_SET_TIMER).putExtra(AlarmClock.EXTRA_LENGTH, seconds!!)
                    .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
                    .apply { label?.let { putExtra(AlarmClock.EXTRA_MESSAGE, it) } })
                return "Timer started for $seconds seconds."
            }
            "install_apk" -> {
                // Android asks once whether Duou may install apps; after that it shows its own install screen.
                if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                    startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    return "allow"
                }
                val apk = File(cacheDir, "update.apk")
                File(a["path"] as? String ?: throw IllegalArgumentException("path is required")).copyTo(apk, overwrite = true)
                val uri = FileProvider.getUriForFile(this, "$packageName.update", apk)
                startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            "dismiss_timer" -> clock(Intent(AlarmClock.ACTION_DISMISS_TIMER))
            "show_timers" -> clock(Intent(AlarmClock.ACTION_SHOW_TIMERS))
            else -> throw IllegalArgumentException("Unknown action ${a["action"]}")
        }
        return "Done."
    }

    private fun clock(i: Intent) = startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))

    /** Exact name first, then a name containing it; unknown names get the list of apps back so Claude can retry. */
    private fun openApp(name: String): String {
        val q = name.trim().lowercase()
        require(q.isNotEmpty()) { "app is required" }
        val apps = packageManager.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .map { it.loadLabel(packageManager).toString() to it.activityInfo.packageName }
        val hit = apps.firstOrNull { it.first.lowercase() == q || it.second == q } ?: apps.firstOrNull { it.first.lowercase().contains(q) }
        if (hit == null) throw IllegalArgumentException("No app called $name. Installed: ${apps.map { it.first }.sorted().joinToString()}")
        startActivity(packageManager.getLaunchIntentForPackage(hit.second)!!.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return "Opened ${hit.first}."
    }
}
