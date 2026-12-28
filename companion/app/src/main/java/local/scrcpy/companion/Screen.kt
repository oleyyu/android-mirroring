package local.scrcpy.companion

import android.os.Build
import androidx.annotation.DrawableRes
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeFlexibleTopAppBar
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.expressiveLightColorScheme
import androidx.compose.material3.rememberTopAppBarState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

@OptIn(ExperimentalTextApi::class)
private val GoogleSans = FontFamily(listOf(400, 500, 600, 700).map {
    Font(R.font.google_sans_flex, weight = FontWeight(it),
        variationSettings = FontVariation.Settings(FontVariation.weight(it)))
})

private val AppTypography = Typography().run {
    fun TextStyle.sans() = copy(fontFamily = GoogleSans)
    copy(
        displaySmall = displaySmall.sans(), headlineLarge = headlineLarge.sans(),
        headlineMedium = headlineMedium.sans(), headlineSmall = headlineSmall.sans(),
        titleLarge = titleLarge.sans(), titleMedium = titleMedium.sans(),
        bodyLarge = bodyLarge.sans(), bodyMedium = bodyMedium.sans(), bodySmall = bodySmall.sans(),
        labelLarge = labelLarge.sans(), labelMedium = labelMedium.sans(),
        titleMediumEmphasized = titleMediumEmphasized.sans(),
        labelLargeEmphasized = labelLargeEmphasized.sans(),
        displaySmallEmphasized = displaySmallEmphasized.sans(),
        headlineMediumEmphasized = headlineMediumEmphasized.sans(),
    )
}

@Composable
fun CompanionTheme(content: @Composable () -> Unit) {
    val context = LocalContext.current
    MaterialExpressiveTheme(
        colorScheme = when {
            // Dynamic colors do not exist on Android 11
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S ->
                if (isSystemInDarkTheme()) darkColorScheme() else expressiveLightColorScheme()
            isSystemInDarkTheme() -> dynamicDarkColorScheme(context)
            else -> dynamicLightColorScheme(context)
        },
        motionScheme = MotionScheme.expressive(),
        typography = AppTypography,
        content = content,
    )
}

/** Fixed hues, like the icons of the system settings. */
private enum class Hue(val light: Long, val dark: Long) {
    GREEN(0xFFC4EED0, 0xFF0F5223),
    ORANGE(0xFFFFDDB8, 0xFF693C00),
    GREY(0xFFE3E3E3, 0xFF474747),
}

@Composable
private fun Badge(@DrawableRes icon: Int, hue: Hue) {
    val dark = isSystemInDarkTheme()
    Surface(
        shape = CircleShape,
        color = Color(if (dark) hue.dark else hue.light),
        contentColor = Color(if (dark) hue.light else hue.dark),
    ) {
        Box(Modifier.size(40.dp), Alignment.Center) {
            Icon(painterResource(icon), null, Modifier.size(22.dp))
        }
    }
}

@Composable
private fun MainSwitch(checked: Boolean, onChange: (Boolean) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    Surface(
        Modifier.fillMaxWidth().clip(CircleShape)
            .toggleable(checked, role = Role.Switch, onValueChange = onChange),
        CircleShape,
        if (checked) scheme.primaryContainer else scheme.surfaceContainerHighest,
        if (checked) scheme.onPrimaryContainer else scheme.onSurface,
    ) {
        Row(Modifier.padding(start = 24.dp, end = 20.dp, top = 18.dp, bottom = 18.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.main_switch), Modifier.weight(1f),
                style = MaterialTheme.typography.titleMediumEmphasized)
            Switch(checked, null, thumbContent = {
                Icon(painterResource(if (checked) R.drawable.ic_check else R.drawable.ic_close), null,
                    Modifier.size(SwitchDefaults.IconSize),
                    tint = if (checked) scheme.primary else scheme.surfaceContainerHighest)
            })
        }
    }
}

@Composable
private fun rowColors() = MaterialTheme.colorScheme.surfaceBright.let {
    ListItemDefaults.segmentedColors(containerColor = it, disabledContainerColor = it)
}

@Composable
private fun StatusRow(
    state: State, onAllow: () -> Unit, onRetry: () -> Unit, onDeveloperOptions: () -> Unit,
) {
    val title = stringResource(when (state.status) {
        Status.OFF, Status.CHECKING -> R.string.status_checking
        Status.READY -> R.string.status_ready
        Status.NO_WIFI -> R.string.status_no_wifi
        Status.NOT_SET_UP -> R.string.status_not_set_up
        Status.SYSTEM -> R.string.status_system
        Status.NOT_ALLOWED -> R.string.status_not_allowed
        Status.FAILED -> R.string.status_failed
    })
    val summary = when (state.status) {
        Status.OFF, Status.CHECKING -> null
        Status.READY -> listOfNotNull(
            if (state.hotspot) stringResource(R.string.hotspot_ready) else state.ssid, state.address,
        ).joinToString("\n")
        Status.NO_WIFI -> stringResource(R.string.summary_no_wifi)
        Status.NOT_SET_UP -> stringResource(R.string.summary_not_set_up)
        Status.SYSTEM -> stringResource(R.string.summary_system)
        Status.NOT_ALLOWED -> state.ssid ?: stringResource(R.string.summary_not_allowed)
        Status.FAILED -> stringResource(R.string.summary_failed)
    }
    SegmentedListItem(
        shapes = ListItemDefaults.segmentedShapes(0, 1),
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        leadingContent = {
            when (state.status) {
                Status.OFF, Status.CHECKING -> LoadingIndicator(Modifier.size(40.dp))
                Status.READY -> Badge(
                    if (state.hotspot) R.drawable.ic_hotspot else R.drawable.ic_check, Hue.GREEN)
                Status.NO_WIFI -> Badge(R.drawable.ic_wifi_off, Hue.GREY)
                Status.SYSTEM -> Badge(R.drawable.ic_check, Hue.GREEN)
                else -> Badge(R.drawable.ic_error, Hue.ORANGE)
            }
        },
        trailingContent = when (state.status) {
            Status.NOT_ALLOWED -> {
                { FilledTonalButton(onAllow) { Text(stringResource(R.string.allow)) } }
            }
            Status.NOT_SET_UP, Status.FAILED -> {
                { FilledTonalButton(onRetry) { Text(stringResource(R.string.retry)) } }
            }
            Status.SYSTEM -> {
                { FilledTonalButton(onDeveloperOptions) { Text(stringResource(R.string.open)) } }
            }
            else -> null
        },
        supportingContent = summary?.let { { Text(it) } },
        verticalAlignment = Alignment.CenterVertically,
        colors = rowColors(),
    ) { Text(title) }
}

@Composable
private fun HotspotRow(checked: Boolean, onChange: (Boolean) -> Unit) {
    SegmentedListItem(
        shapes = ListItemDefaults.segmentedShapes(0, 1),
        leadingContent = { Badge(R.drawable.ic_hotspot, Hue.GREY) },
        trailingContent = { Switch(checked, onChange) },
        supportingContent = { Text(stringResource(R.string.summary_hotspot)) },
        verticalAlignment = Alignment.CenterVertically,
        colors = rowColors(),
    ) { Text(stringResource(R.string.hotspot)) }
}

@Composable
fun MainScreen(
    on: Boolean, state: State, networks: List<String>, hotspot: Boolean, root: Boolean,
    onToggle: (Boolean) -> Unit, onAllow: () -> Unit, onHotspot: (Boolean) -> Unit,
    onRemove: (String) -> Unit, onRetry: () -> Unit, onDeveloperOptions: () -> Unit,
) {
    val background = MaterialTheme.colorScheme.surfaceContainer
    val scroll = TopAppBarDefaults.exitUntilCollapsedScrollBehavior(rememberTopAppBarState())
    Scaffold(
        Modifier.nestedScroll(scroll.nestedScrollConnection),
        containerColor = background,
        topBar = {
            LargeFlexibleTopAppBar(
                title = { Text(stringResource(R.string.app_name)) },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = background, scrolledContainerColor = background),
                scrollBehavior = scroll,
            )
        },
    ) { insets ->
        LazyColumn(
            Modifier.padding(top = insets.calculateTopPadding()),
            contentPadding = PaddingValues(16.dp, 8.dp, 16.dp, 24.dp + insets.calculateBottomPadding()),
        ) {
            item { MainSwitch(on, onToggle) }
            if (on || state.status.isExplanation) {
                item {
                    Box(Modifier.padding(top = 24.dp)) {
                        StatusRow(state, onAllow, onRetry, onDeveloperOptions)
                    }
                }
            }
            if (on && root) item { Box(Modifier.padding(top = 24.dp)) { HotspotRow(hotspot, onHotspot) } }
            if (on && root && networks.isNotEmpty()) item {
                Column(Modifier.padding(top = 24.dp)) {
                    Text(
                        stringResource(R.string.networks_title),
                        Modifier.padding(start = 16.dp, bottom = 8.dp).semantics { heading() },
                        style = MaterialTheme.typography.labelLargeEmphasized,
                        color = MaterialTheme.colorScheme.primary,
                    )
                    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                        networks.forEachIndexed { i, ssid ->
                            SegmentedListItem(
                                shapes = ListItemDefaults.segmentedShapes(i, networks.size),
                                trailingContent = {
                                    IconButton({ onRemove(ssid) }) {
                                        Icon(painterResource(R.drawable.ic_delete),
                                            stringResource(R.string.remove, ssid))
                                    }
                                },
                                verticalAlignment = Alignment.CenterVertically,
                                colors = rowColors(),
                            ) { Text(ssid) }
                        }
                    }
                }
            }
            item {
                Text(
                    stringResource(when {
                        on && !root -> R.string.note_on_no_root
                        on && networks.isNotEmpty() -> R.string.note_on
                        else -> R.string.note_off
                    }),
                    Modifier.padding(start = 16.dp, end = 16.dp, top = 16.dp),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}
