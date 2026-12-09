package panes

/*
More than one Panes window. Each is its own Panes, a process of its own:
the app keeps one strip of windows, in globals. Right click the Dock icon
and choose New Window, or press ⇧⌘N.

The new one is told where to go, a step down and right of this one as
macOS cascades windows, and which folder its shells start in: the focused
window's, as in Ghostty.
*/

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import NS "vendor:darwin/AppKit"
import ObjC "core:sys/darwin/ObjectiveC"
import ui "../058-frost/frost"

start_dir: string // where the first shells start: --dir, or home without it

@(private = "file") dock_menu: ^NS.Menu
@(private = "file") cascade_from: Maybe(NS.Point) // --at: the top left of the window that opened this one

// Reads the arguments a new instance was given.
parse_args :: proc() {
	for i := 1; i + 1 < len(os.args); i += 1 {
		switch os.args[i] {
		case "--dir":
			start_dir = os.args[i + 1]
		case "--at":
			xy := strings.split(os.args[i + 1], ",", context.temp_allocator)
			if len(xy) != 2 do continue
			x, ok1 := strconv.parse_f64(xy[0])
			y, ok2 := strconv.parse_f64(xy[1])
			if ok1 && ok2 do cascade_from = NS.Point{NS.Float(x), NS.Float(y)}
		}
	}
}

// Gives the app its Dock menu and, if it was opened from another Panes,
// moves its window clear of that one's. AppKit asks the app's delegate for
// the menu each time the icon is right clicked; glass sets no delegate.
dock_init :: proc() {
	class := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "PanesAppDelegate", 0)
	ObjC.class_addMethod(class, ObjC.sel_registerName("applicationDockMenu:"), auto_cast dock_menu_cb, "@@:@")
	ObjC.class_addMethod(class, ObjC.sel_registerName("newWindow:"), auto_cast new_window_cb, "v@:@")
	ObjC.objc_registerClassPair(class)
	delegate := intrinsics.objc_send(^NS.Object, intrinsics.objc_send(^NS.Object, cast(^NS.Object)cast(uintptr)class, "alloc"), "init")

	dock_menu = NS.Menu.alloc()->init()
	item := NS.MenuItem.alloc()->initWithTitle(NS.AT("New Window"), intrinsics.objc_find_selector("newWindow:"), NS.AT(""))
	item->setTarget(delegate)
	dock_menu->addItem(item)
	item->release()
	// The application holds its delegate weakly: this one is never released.
	intrinsics.objc_send(nil, NS.Application_sharedApplication(), "setDelegate:", delegate)

	// Where the window that opened this one is, and then a step on from there.
	// Each step is also kept on the screen.
	if at, ok := cascade_from.?; ok {
		win := ui.ctx.window.os_window
		next := intrinsics.objc_send(NS.Point, win, "cascadeTopLeftFromPoint:", at)
		intrinsics.objc_send(NS.Point, win, "cascadeTopLeftFromPoint:", next)
	}
}

@(private = "file")
dock_menu_cb :: proc "c" (self: ^intrinsics.objc_object, _cmd: ^intrinsics.objc_selector, sender: ^NS.Object) -> ^NS.Menu {
	return dock_menu
}

@(private = "file")
new_window_cb :: proc "c" (self: ^intrinsics.objc_object, _cmd: ^intrinsics.objc_selector, sender: ^NS.Object) {
	context = ui.ctx.window.odin_context
	new_instance()
}

// Starts another Panes. In Panes.app it goes through open -n, so macOS
// launches it as an app of its own; a plain build runs its binary again.
new_instance :: proc() {
	bundle := intrinsics.objc_send(^NS.Object, cast(^NS.Object)cast(uintptr)intrinsics.objc_find_class("NSBundle"), "mainBundle")
	bundle_path := intrinsics.objc_send(^NS.String, bundle, "bundlePath")->odinString()
	exe := intrinsics.objc_send(^NS.String, bundle, "executablePath")->odinString()

	frame := ui.ctx.window.os_window->frame()
	top_left := NS.Point{frame.origin.x, frame.origin.y + frame.size.height} // AppKit's y goes up

	argv: [dynamic]cstring
	argv.allocator = context.temp_allocator
	arg :: proc(argv: ^[dynamic]cstring, s: string) { append(argv, strings.clone_to_cstring(s, context.temp_allocator)) }
	path: string
	if strings.has_suffix(bundle_path, ".app") {
		path = "/usr/bin/open"
		arg(&argv, path); arg(&argv, "-n"); arg(&argv, bundle_path); arg(&argv, "--args")
	} else {
		path = exe
		arg(&argv, path)
	}
	arg(&argv, "--at"); arg(&argv, fmt.tprintf("%v,%v", top_left.x, top_left.y))
	if focused != nil {
		if dir := pane_cwd(focused.pane); dir != "" {
			arg(&argv, "--dir"); arg(&argv, dir)
		}
	}
	append(&argv, nil)

	env, _ := os.environ(context.temp_allocator)
	envp: [dynamic]cstring
	envp.allocator = context.temp_allocator
	for kv in env do append(&envp, strings.clone_to_cstring(kv, context.temp_allocator))
	append(&envp, nil)

	// Exited children are reaped by the system: term_open ignores SIGCHLD.
	pid: posix.pid_t
	if err := posix.posix_spawn(&pid, strings.clone_to_cstring(path, context.temp_allocator), nil, nil, raw_data(argv), raw_data(envp)); err != .NONE {
		fmt.eprintln("panes: could not start another:", posix.strerror(err))
	}
}
