package funkin.backend.system.crash;

/**
 * Platform-agnostic entry point for native crash reporting.
 *
 * The real work lives in one class per platform:
 *   NativeCrashWindows  -- crash.sym (-Dcrash_sym) or the link pdb (default),
 *                          RtlVirtualUnwind over .pdata, extra abort/terminate/
 *                          purecall/invalid-parameter handlers, and the Haxe
 *                          exception stack bridge (csym_haxe_stack.h)
 *   NativeCrashPosix    -- crash.sym + _Unwind_Backtrace         (Linux/macOS, todo)
 *
 * Windows release builds never compile hxcpp's shadow stack (debug builds keep
 * HXCPP_STACK_LINE/TRACE); without any symbols the crash filter still installs
 * and reports module+offset frames.
 */
final class NativeCrash {
	/**
	 * Installs the crash filter and loads the platform's symbol source
	 * (crash.sym for CRASH_SYM builds, the pdb otherwise). Returns false when
	 * no symbols are available; the filter is installed anyway. Idempotent:
	 * safe to call from early startup and again from CrashHandler.init.
	 */
	public static function install():Bool {
		#if (cpp && windows)
		return NativeCrashWindows.install();
		#else
		return false;
		#end
	}

	/** True when a symbol source loaded; used to decide what to tell the user. */
	public static function ready():Bool {
		#if (cpp && windows)
		return NativeCrashWindows.ready();
		#else
		return false;
		#end
	}

	/** Stores the build commit used in native crash report headers. */
	public static function setBuildInfo(commit:String):Void {
		#if (cpp && windows)
		NativeCrashWindows.setBuildInfo(commit);
		#end
	}

	/**
	 * Deliberate crash for verifying the chain: run the exe with --test-crash
	 * (default av) or --test-crash=<abort|terminate|purecall|invalid|fastfail|stackoverflow>.
	 */
	public static function testCrash(mode:String = "av"):Void {
		#if (cpp && windows)
		NativeCrashWindows.testCrash(mode);
		#end
	}
}
