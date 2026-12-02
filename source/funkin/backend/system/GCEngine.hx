package funkin.backend.system;

/**
 * Per-frame garbage-collection scheduling.
 *
 * The native side samples heap pressure and decides whether a collection is
 * needed; this class is the driver and the tuning surface.  The hxcpp
 * runtime in this fork is incremental-only, and its pacer is tick-driven,
 * so tick() must be called every frame in every build.
 */
class GCEngine
{
	public static var enabled:Bool = true;

	/**
	 * Explicit per-frame GC work budget in microseconds.
	 * 0 lets the native pacer pick one from the fastest recent frame, which
	 * adapts to the machine instead of a fixed value that only fits one.
	 */
	public static var budgetMicros:Int = 0;

	/** Allow a full (major) collection when the heap is nearly full. */
	public static var allowFull:Bool = true;

	/**
	 * Crash-repro harness (-crashtest): calls MemoryUtil.clearMajor() every
	 * 5 seconds, no input required, so a run with -song exercises the
	 * major-collect vs. incremental-cycle interaction deterministically.
	 */
	public static var crashTest:Bool = false;
	static var crashTestTimer:Float = 0;

	/**
	 * Background stress test (-bgfull): no auto-pause and no focus-loss frame
	 * throttling, so an unfocused window runs at the same frame rate as real
	 * gameplay and the GC sees the real allocation rate.
	 */
	public static var bgFullSpeed:Bool = false;
	static var bgFullApplied:Bool = false;

	/**
	 * Deterministic crash-repro (-gcballoon): replays the frag-finish crash
	 * preconditions on a fixed schedule instead of waiting for the flaky
	 * natural trigger.  One iteration =
	 *   1. balloon the heap to ~1GB with garbage (65K Immix blocks)
	 *   2. drop it and run a major collect, so the shrink releases ~1GB of
	 *      empty block groups through the deferred-free queue
	 *   3. hammer small allocations to refill the heap, so the pacer starts
	 *      a new incremental cycle and the allocator stalls hit the
	 *      frag-finish path while that cycle is active
	 * Crash under cdb with a dump armed, or the loop runs clean and the
	 * chain is exonerated.
	 */
	public static var balloonTest:Bool = false;
	public static var balloonMainOnly:Bool = false;
	static var balloonTimer:Float = 0;
	static var balloonPhase:Int = 0;
	public static var balloonIterations:Int = 0;
	static var balloonWorkerAlive:Bool = false;
	/** One-shot: the GC crash-dump filter reinstall flag (see tick). */
	static var dumpFilterReapplied:Bool = false;

	/**
	 * @param deltaTime Time since the last frame, in milliseconds.
	 *
	 * The native pacer smooths deltaTime and derives the budget from the
	 * fastest recent frame: a frame-time-derived budget that grows with the
	 * current frame would feed back into even longer frames.
	 */
	public static function tick(deltaTime:Float = 0):Void
	{
		if (!enabled) return;

	#if (cpp && HXCPP_GC_FRAME_TICK)
	// Only the incremental-GC hxcpp runtime exports the frame tick; the
	// stock runtime has no such symbol and the call would fail to link.
	untyped __cpp__("::__hxcpp_gc_frame_tick({0}, {1}, {2})", budgetMicros, allowFull, deltaTime);
	// Reinstall the GC crash-dump filter on the first tick: the engine's own
	// crash handler (CrashOverlay) registers via SetUnhandledExceptionFilter
	// after the GC init and replaces it - the last registration wins, and
	// without this the GC diagnostic dumps never land.
	if (!dumpFilterReapplied) {
		dumpFilterReapplied = true;
		// Only the patched gcgc runtime exports this; guard so the engine
		// compiles against a stock gcgc checkout too (A/B compare builds).
	#if GC_DUMP_FILTER_HOOK
		untyped __cpp__("::hx::__hxcpp_gc_reinstall_dump_filter()");
	#end
	}
	#end

		if (bgFullSpeed && !bgFullApplied) {
			bgFullApplied = true;
			FlxG.autoPause = false;
			FlxG.game.focusLostFramerate = 1000;
			if (FlxG.stage != null) FlxG.stage.frameRate = 1000;
		}

		if (crashTest) {
			// Background/unfocused runs must keep playing: force auto-pause off.
			if (FlxG.autoPause) FlxG.autoPause = false;
			if (FlxG.game.focusLostFramerate < 1000) FlxG.game.focusLostFramerate = 1000;
			crashTestTimer += deltaTime;
			if (crashTestTimer >= 5) {
				crashTestTimer = 0;
				funkin.backend.utils.MemoryUtil.clearMajor();
			}
		}

		if (balloonTest) {
			// Background/unfocused runs must keep playing: force auto-pause off.
			if (FlxG.autoPause) FlxG.autoPause = false;
			if (FlxG.game.focusLostFramerate < 1000) FlxG.game.focusLostFramerate = 1000;
			// A worker thread hammering small allocations concurrently: the
			// natural crash's frag-finish fires from a NON-main thread's
			// allocation path (a stalled background mutator), while the
			// main-thread-only harness survived the identical heap state.
			if (!balloonWorkerAlive && !balloonMainOnly) {
				balloonWorkerAlive = true;
				sys.thread.Thread.create(() -> {
					while (balloonWorkerAlive) {
						var s = "";
						for (i in 0...40) s += "x";
					}
				});
			}
			balloonTimer += deltaTime;
			switch (balloonPhase) {
				case 0: // balloon: ~1GB of garbage committed in bursts over ~1s
					#if cpp
					var t = untyped __cpp__("__hxcpp_time_stamp()");
					var burst:Array<Int> = [];
					while (untyped __cpp__("__hxcpp_time_stamp()") - t < 0.02) {
						var a = new Array<Int>();
						for (i in 0...8192) a.push(i);
						burst.push(a[0]);
					}
					#end
					if (balloonTimer >= 1000) {
						balloonTimer = 0;
						balloonPhase = 1;
						#if gcbootlog
						sys.io.File.append("gctest_boot.log").writeString("balloon: phase 0 done, dropping\n");
						#end
					}
				case 1: // drop the garbage and force a major collect (shrink fires here)
					#if cpp
					untyped __cpp__("::__hxcpp_collect(true)");
					#end
					balloonPhase = 2;
					balloonTimer = 0;
					#if gcbootlog
					sys.io.File.append("gctest_boot.log").writeString("balloon: collect done (shrink released), hammering\n");
					#end
				case 2: // hammer small allocations: refill the heap so the pacer
				        // starts a cycle and the allocator stalls hit frag-finish
					#if cpp
					var t = untyped __cpp__("__hxcpp_time_stamp()");
					while (untyped __cpp__("__hxcpp_time_stamp()") - t < 0.02) {
						var s = "";
						for (i in 0...40) s += "x";
					}
					#end
					if (balloonTimer >= 4000) {
						balloonIterations++;
						balloonTimer = 0;
						balloonPhase = 0;
						#if gcbootlog
						sys.io.File.append("gctest_boot.log").writeString("balloon: iteration " + balloonIterations + " survived\n");
						#end
					}
			}
		}
	}

	/** Minimum frames between two frame-driven collections. */
	public static function setFrameInterval(frames:Int):Void
	{
		#if (cpp && HXCPP_GC_FRAME_TICK)
		untyped __cpp__("::__hxcpp_gc_set_frame_interval({0})", frames);
		#end
	}

	/** Current heap pressure as used bytes / target working memory. */
	public static function pressure():Float
	{
		#if (cpp && HXCPP_GC_FRAME_TICK)
		return untyped __cpp__("::__hxcpp_gc_frame_pressure()");
		#else
		return 0.0;
		#end
	}
}
