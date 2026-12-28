// Modified for Android Mirroring, see NOTICE.md
#include "common.h"

#include <stdbool.h>
#include <stdio.h>
#ifdef HAVE_V4L2
# include <libavdevice/avdevice.h>
#endif
#include <SDL3/SDL.h>

#include "cli.h"
#include "events.h"
#include "options.h"
#include "scrcpy.h"
#ifdef HAVE_USB
# include "usb/scrcpy_otg.h"
#endif
#include "util/log.h"
#include "util/net.h"
#include "util/term.h"
#include "version.h"
#ifdef HAVE_MIRROR_UI
# include "sys/darwin/mirror_ui.h"
# include "sys/darwin/mirror_settings.h"
# include "sys/darwin/wireless.h"
#endif

#ifdef _WIN32
#include <windows.h>
#include "util/str.h"
#endif

static int
main_scrcpy(int argc, char *argv[]) {
#ifdef _WIN32
    // disable buffering, we want logs immediately
    // even line buffering (setvbuf() with mode _IOLBF) is not sufficient
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);
#endif

    printf("scrcpy " SCRCPY_VERSION
           " <https://github.com/Genymobile/scrcpy>\n");

    // Configure logs before parsing the arguments, which may log messages
    sc_log_configure();

    struct scrcpy_cli_args args = {
        .opts = scrcpy_options_default,
        .help = false,
        .version = false,
        .pause_on_exit = SC_PAUSE_ON_EXIT_UNDEFINED,
    };

#ifndef NDEBUG
    args.opts.log_level = SC_LOG_LEVEL_DEBUG;
#endif

#ifdef HAVE_MIRROR_UI
    // The application always uses its own UI
    args.opts.mirror_ui = sc_mirror_ui_init_bundle();
    bool is_app = args.opts.mirror_ui;
    if (is_app) {
        // The settings of the application, before the command line arguments
        sc_mirror_settings_apply(&args.opts, false);
    }
#endif

    enum scrcpy_exit_code ret;

    bool term_title_saved = false;

    if (!scrcpy_init_from_argv(&args, argc, argv)) {
        ret = SCRCPY_EXIT_FAILURE;
        goto end;
    }

    if (args.opts.update_terminal_title) {
        sc_term_save_title();
        sc_term_set_title("scrcpy");
        term_title_saved = true;
    }

    if (args.help) {
        scrcpy_print_usage(argv[0]);
        ret = SCRCPY_EXIT_SUCCESS;
        goto end;
    }

    if (args.version) {
        scrcpy_print_version();
        ret = SCRCPY_EXIT_SUCCESS;
        goto end;
    }

#ifdef HAVE_V4L2
    if (args.opts.v4l2_device) {
        avdevice_register_all();
    }
#endif

    if (!net_init()) {
        ret = SCRCPY_EXIT_FAILURE;
        goto end;
    }

#ifdef HAVE_MIRROR_UI
    // The command line (--mirror-ui) connects immediately
    if (is_app && args.opts.mirror_ui && !args.opts.list) {
        if (!sc_mirror_ui_wait_start(&args.opts)) {
            // The user closed the window
            ret = SCRCPY_EXIT_SUCCESS;
            goto net_cleanup;
        }
        // The settings changed in the meantime
        sc_mirror_settings_apply(&args.opts, true);
    }
#endif

    if (!sc_main_thread_init()) {
        ret = SCRCPY_EXIT_FAILURE;
        goto net_cleanup;
    }

#ifdef HAVE_USB
    ret = args.opts.otg ? scrcpy_otg(&args.opts) : scrcpy(&args.opts);
#else
    ret = scrcpy(&args.opts);
#endif

    sc_main_thread_destroy();

#ifdef HAVE_MIRROR_UI
    while (args.opts.mirror_ui && ret != SCRCPY_EXIT_SUCCESS) {
        if (!sc_mirror_ui_wait_retry(ret == SCRCPY_EXIT_DISCONNECTED)) {
            // The user closed the window
            ret = SCRCPY_EXIT_SUCCESS;
            break;
        }

        // The port may have changed
        sc_wireless_disconnect();

        // The settings changed in the meantime
        sc_mirror_settings_apply(&args.opts, true);

        if (!sc_main_thread_init()) {
            ret = SCRCPY_EXIT_FAILURE;
            break;
        }
        ret = scrcpy(&args.opts);
        sc_main_thread_destroy();
    }
    sc_wireless_disconnect();
#endif

net_cleanup:
    net_cleanup();

end:
    if (args.pause_on_exit == SC_PAUSE_ON_EXIT_TRUE ||
            (args.pause_on_exit == SC_PAUSE_ON_EXIT_IF_ERROR &&
                ret != SCRCPY_EXIT_SUCCESS)) {
        printf("Press Enter to continue...\n");
        getchar();
    }

    if (term_title_saved) {
        sc_term_set_title(""); // fallback if restore is ignored
        sc_term_restore_title();
    }

    return ret;
}

int
main(int argc, char *argv[]) {
#ifndef _WIN32
    return main_scrcpy(argc, argv);
#else
    (void) argc;
    (void) argv;
    int wargc;
    wchar_t **wargv = CommandLineToArgvW(GetCommandLineW(), &wargc);
    if (!wargv) {
        LOG_OOM();
        return SCRCPY_EXIT_FAILURE;
    }

    char **argv_utf8 = malloc((wargc + 1) * sizeof(*argv_utf8));
    if (!argv_utf8) {
        LOG_OOM();
        LocalFree(wargv);
        return SCRCPY_EXIT_FAILURE;
    }

    argv_utf8[wargc] = NULL;

    for (int i = 0; i < wargc; ++i) {
        argv_utf8[i] = sc_str_from_wchars(wargv[i]);
        if (!argv_utf8[i]) {
            LOG_OOM();
            for (int j = 0; j < i; ++j) {
                free(argv_utf8[j]);
            }
            LocalFree(wargv);
            free(argv_utf8);
            return SCRCPY_EXIT_FAILURE;
        }
    }

    LocalFree(wargv);

    int ret = main_scrcpy(wargc, argv_utf8);

    for (int i = 0; i < wargc; ++i) {
        free(argv_utf8[i]);
    }
    free(argv_utf8);

    return ret;
#endif
}
