package local.scrcpy.companion

import android.content.Context
import java.io.File

/**
 * Mirroring over the phone hotspot, when there is no Wi-Fi network to share: the Mac joins the
 * hotspot of the phone and connects to its gateway, on [PORT].
 *
 * Wireless debugging only works while the phone is a Wi-Fi client, so while the hotspot is on,
 * adbd listens on a fixed TCP port instead (the same as `adb tcpip`). The firewall drops the
 * connections to this port from any other interface (cellular, Wi-Fi). Only the computers already
 * trusted can connect.
 *
 * There is no event for the hotspot that an app could receive without running, so a root shell
 * script waits for the network changes (`ip monitor`, which costs nothing while waiting). It
 * leaves the cgroup of the app, which is killed along with the app.
 */
object Hotspot {
    const val PORT = 5555
    private const val DIR = "/dev/mirroring_hotspot"

    private val SCRIPT = """
        |PORT=$PORT
        |CHAIN=mirroring_adb
        |DIR=$DIR
        |
        |running() { [ -f ${'$'}DIR/pid ] && kill -0 "${'$'}(cat ${'$'}DIR/pid)" 2>/dev/null; }
        |
        |tethered() {
        |    dumpsys tethering 2>/dev/null | sed -n 's/^ *\([^ ]*\) - TetheredState.*/\1/p'
        |}
        |
        |firewall() {
        |    for t in iptables ip6tables; do
        |        ${'$'}t -w -N ${'$'}CHAIN 2>/dev/null
        |        ${'$'}t -w -F ${'$'}CHAIN
        |        ${'$'}t -w -C INPUT -p tcp --dport ${'$'}PORT -j ${'$'}CHAIN 2>/dev/null \
        |            || ${'$'}t -w -I INPUT -p tcp --dport ${'$'}PORT -j ${'$'}CHAIN
        |        ${'$'}t -w -A ${'$'}CHAIN -i lo -j RETURN
        |        for i in "${'$'}@"; do ${'$'}t -w -A ${'$'}CHAIN -i "${'$'}i" -j RETURN; done
        |        ${'$'}t -w -A ${'$'}CHAIN -j DROP
        |    done
        |}
        |
        |unfirewall() {
        |    for t in iptables ip6tables; do
        |        ${'$'}t -w -D INPUT -p tcp --dport ${'$'}PORT -j ${'$'}CHAIN 2>/dev/null
        |        ${'$'}t -w -F ${'$'}CHAIN 2>/dev/null
        |        ${'$'}t -w -X ${'$'}CHAIN 2>/dev/null
        |    done
        |}
        |
        |restart_adbd() {
        |    [ "${'$'}(getprop init.svc.adbd)" = running ] && setprop ctl.restart adbd
        |}
        |
        |# Make adbd listen on the port, or restore the previous state
        |listen() {
        |    if [ "${'$'}1" = on ]; then
        |        [ "${'$'}(getprop service.adb.tcp.port)" = ${'$'}PORT ] && return
        |        [ -f ${'$'}DIR/old_port ] || getprop service.adb.tcp.port > ${'$'}DIR/old_port
        |        setprop service.adb.tcp.port ${'$'}PORT
        |        if [ "${'$'}(settings get global adb_enabled)" != 1 ]; then
        |            touch ${'$'}DIR/adb_was_off
        |            settings put global adb_enabled 1
        |            sleep 1
        |        fi
        |        restart_adbd
        |    elif [ -f ${'$'}DIR/old_port ]; then
        |        setprop service.adb.tcp.port "${'$'}(cat ${'$'}DIR/old_port)"
        |        rm ${'$'}DIR/old_port
        |        restart_adbd
        |        if [ -f ${'$'}DIR/adb_was_off ]; then
        |            settings put global adb_enabled 0
        |            rm ${'$'}DIR/adb_was_off
        |        fi
        |    fi
        |}
        |
        |apply() {
        |    ifaces=${'$'}(tethered)
        |    addresses=
        |    for i in ${'$'}ifaces; do
        |        ip=${'$'}(ip -4 -o addr show "${'$'}i" | sed -n 's/.* inet \([0-9.]*\).*/\1/p' | head -n 1)
        |        [ -n "${'$'}ip" ] && addresses="${'$'}addresses ${'$'}ip:${'$'}PORT"
        |    done
        |    state=${'$'}(echo ${'$'}addresses)
        |    [ "${'$'}state" = "${'$'}(cat ${'$'}DIR/state 2>/dev/null)" ] && [ -n "${'$'}started" ] && return
        |    started=1
        |    firewall ${'$'}ifaces
        |    if [ -n "${'$'}ifaces" ]; then listen on; else listen off; fi
        |    echo "${'$'}state" > ${'$'}DIR/state
        |}
        |
        |run() {
        |    mkdir -p ${'$'}DIR
        |    running && exit 0
        |    echo ${'$'}${'$'} > ${'$'}DIR/pid
        |    echo ${'$'}${'$'} > /sys/fs/cgroup/cgroup.procs 2>/dev/null
        |    while :; do
        |        apply
        |        ip monitor link address 2>/dev/null | while read -r _; do
        |            # Several events in a row, and the tethering state changes a bit later
        |            while read -r -t 2 _; do :; done
        |            apply
        |            sleep 3
        |            apply
        |        done
        |        sleep 10
        |    done
        |}
        |
        |case "${'$'}1" in
        |    start)
        |        # Nothing must keep the output of su open: exec closes the inherited sockets
        |        { running || exec setsid sh "${'$'}0" run; } </dev/null >/dev/null 2>&1 &
        |        for i in 1 2 3 4 5 6 7 8 9 10; do
        |            [ -f ${'$'}DIR/state ] && break
        |            sleep 0.2
        |        done
        |        ;;
        |    run) run ;;
        |    stop)
        |        [ -d ${'$'}DIR ] || exit 0
        |        running && pkill -s "${'$'}(cat ${'$'}DIR/pid)"
        |        unfirewall
        |        listen off
        |        rm -rf ${'$'}DIR
        |        ;;
        |    state) cat ${'$'}DIR/state 2>/dev/null ;;
        |esac
        |""".trimMargin()

    private fun prefs(c: Context) = c.getSharedPreferences("mirroring", Context.MODE_PRIVATE)
    fun isOn(c: Context) = prefs(c).getBoolean("hotspot", true)
    fun setOn(c: Context, on: Boolean) = prefs(c).edit().putBoolean("hotspot", on).apply()

    private fun script(c: Context): String {
        val file = File(c.filesDir, "hotspot.sh")
        if (!file.exists() || file.readText() != SCRIPT) file.writeText(SCRIPT)
        return "sh '${file.absolutePath}'"
    }

    /** Start or stop the script, according to the settings. Return the addresses, if any. */
    fun sync(c: Context, restart: Boolean = false): String? {
        val sh = script(c)
        if (!Mirror.isOn(c) || !isOn(c)) {
            Mirror.su("$sh stop")
            return null
        }
        val out = Mirror.su((if (restart) "$sh stop; " else "") + "$sh start; $sh state")
        return out?.trim()?.ifEmpty { null }
    }

    fun stop(c: Context) = Mirror.su("${script(c)} stop")
}
