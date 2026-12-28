package local.scrcpy.companion

import kotlin.system.exitProcess

/**
 * Runs as root, by app_process: `RootMain [bssid]`. Print the port of wireless debugging.
 *
 * Enabling the "adb_wifi_enabled" setting is not sufficient: for each new access point, the system
 * asks for a confirmation. This is the call executed when the user accepts it. It fails unless
 * bssid is the current access point.
 */
object RootMain {
    @JvmStatic
    fun main(args: Array<String>) {
        try {
            val binder = Class.forName("android.os.ServiceManager")
                .getMethod("getService", String::class.java).invoke(null, "adb")
            val manager = Class.forName("android.debug.IAdbManager\$Stub")
                .getMethod("asInterface", android.os.IBinder::class.java).invoke(null, binder)
            val type = Class.forName("android.debug.IAdbManager")
            if (args.isNotEmpty()) {
                type.getMethod("allowWirelessDebugging", Boolean::class.java, String::class.java)
                    .invoke(manager, true, args[0])
            }
            // adbd needs some time to open its port
            val getPort = type.getMethod("getAdbWirelessPort")
            repeat(24) {
                val port = getPort.invoke(manager) as Int
                if (port > 0) {
                    println("port=$port")
                    exitProcess(0)
                }
                Thread.sleep(250)
            }
            println("no port")
            exitProcess(0)
        } catch (e: Throwable) {
            println("failed: ${e.cause ?: e}")
        }
        exitProcess(1)
    }
}
