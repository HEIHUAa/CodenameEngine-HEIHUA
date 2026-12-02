package funkin.backend.system;

#if cpp
import cpp.vm.Gc;
#end

/**
 * Object-graph census (-gccensus).
 *
 * Answers three questions from one file (gc_census.log, next to gc_perf.log):
 *   1. who holds the live object graph that the mark walk pays for
 *      (native per-class table: instance count + approximate bytes)
 *   2. who holds the large blob bytes (Haxe-side cache accounting:
 *      flixel bitmap cache, openfl asset cache, sound buffers)
 *   3. who references the heaviest classes (native first-touch owner
 *      attribution: for each top class, which class was holding the reference
 *      through which each live object was first reached during the mark walk;
 *      "(root)" = reached straight from stack/statics), plus a per-class
 *      allocation-size histogram (128-byte Immix rows).
 *
 * Note for reading the table: hxcpp allocates every Haxe closure (local
 * function, lambda, bound method) as a hx::LocalFunc/hx::Object subclass
 * without its own class, so closures all report as the "Dynamic" class row;
 * "Array" rows include the element storage inline (bytes ~ element count).
 *
 * Enable with -gccensus.  While enabled it dumps every `cadenceSeconds` from
 * GCEngine.tick plus any explicit dump(tag) call sites (PlayState.create end).
 * Each dump costs one extra full collect (~one pause) plus cache iteration,
 * so it stays off in normal play.
 */
class GcCensus
{
	public static var enabled:Bool = false;

	/** Seconds between automatic dumps while enabled. */
	public static var cadenceSeconds:Float = 10;
	static var cadenceTimer:Float = 0;

	public static function tick(deltaTime:Float):Void
	{
		if (!enabled) return;
		// lime passes deltaTime in MILLISECONDS (see GCEngine.tick doc);
		// normalize to seconds so cadenceSeconds means what it says.
		cadenceTimer += deltaTime * 0.001;
		if (cadenceTimer >= cadenceSeconds)
		{
			cadenceTimer = 0;
			dump(autoTag());
		}
	}

	static function autoTag():String
	{
		var st = flixel.FlxG.state;
		return st == null ? "nostate" : Type.getClassName(Type.getClass(st));
	}

	/**
	 * One census dump.  Haxe side writes the header + blob sums, then the
	 * native call runs a full collect and appends the per-class live table.
	 */
	public static function dump(tag:String):Void
	{
		#if cpp
		try
		{
			var out = sys.io.File.append("gc_census.log");
			out.writeString('=== census time=${Date.now().toString()} tag=$tag\n');
			#if cpp
			out.writeString('heap used=${Gc.memInfo64(Gc.MEM_INFO_USAGE)} large=${Gc.memInfo64(Gc.MEM_INFO_LARGE)} reserved=${Gc.memInfo64(Gc.MEM_INFO_RESERVED)}\n');
			#end
			#if (cpp && windows)
			// Process-wide numbers as seen by Task Manager / the FPS panel's
			// second value (GetProcessMemoryInfo via Windows.hx):  workingSet
			// is the current physical-ram residency, wsPeak is the high-water
			// mark since boot (catches load-time spikes the 10s cadence
			// misses), commit is the pagefile-backed charge that stays even
			// after pages are trimmed.
			out.writeString('procmem workingSet=${Math.floor(funkin.backend.utils.native.Windows.getCurrentProcessMemory() / 1048576)}MB wsPeak=${Math.floor(funkin.backend.utils.native.Windows.getCurrentProcessMemoryPeak() / 1048576)}MB commit=${Math.floor(funkin.backend.utils.native.Windows.getCurrentProcessCommit() / 1048576)}MB\n');
			#end
			dumpBitmapCache(out);
			dumpAssetCache(out);
			dumpAudio(out);
			auditNoteExtras(out);
			out.writeString('\n');
			out.close();
			untyped __cpp__("__hxcpp_gc_census_dump()");
		}
		catch (e:Dynamic)
		{
			// Diagnostics must never break the game.
		}
		#end
	}

	#if (cpp && windows)
	// Native process-memory probes live in funkin.backend.utils.native.Windows
	// (its @:cppFileCode pulls in the psapi declarations; duplicating them
	// here would compile without them).
	#end

	/**
	 * Haxe-side audit of the note.extra maps.  The census ownership table
	 * showed every note's StringMap holding closures that capture that note's
	 * animations (Note -> StringMap -> closure -> FlxAnimation), but the
	 * native census can't see field NAMES.  Walk the live notes and report
	 * which extra keys hold function values - that pins the exact writer.
	 */
	static function auditNoteExtras(out:sys.io.FileOutput):Void
	{
		#if cpp
		try
		{
			var ps = funkin.game.PlayState.instance;
			if (ps == null || ps.strumLines == null) return;

			var notes = 0, entries = 0, fnVals = 0;
			var fnKeys = new Map<String, Int>();
			var samples = 0;
			// Controller-side suspects: the deprecated callback function
			// fields (script-compat surface) and non-FlxAnimation values
			// inside _animations.
			var cbCallback = 0, cbFinish = 0, cbPlay = 0, cbLoop = 0;
			var animMapEntries = 0, animMapNonFlx = 0;
			for (sl in ps.strumLines.members)
			{
				if (sl == null || sl.notes == null || sl.notes.members == null) continue;
				for (note in sl.notes.members)
				{
					if (note == null) continue;
					notes++;
					for (k => v in note.extra)
					{
						entries++;
						if (Reflect.isFunction(v))
						{
							fnVals++;
							fnKeys.set(k, (fnKeys.get(k) ?? 0) + 1);
							if (samples < 4)
							{
								samples++;
								try
								{
									out.writeString('    extra["$k"] on note (type=${note.noteType}) is a function, captures=${Type.getClassName(Type.getClass(v))}\n');
								}
								catch (e:Dynamic) {}
							}
						}
					}
					var ctl = note.animation;
					if (ctl == null) continue;
					if (Reflect.isFunction(ctl.callback)) cbCallback++;
					if (Reflect.isFunction(ctl.finishCallback)) cbFinish++;
					if (Reflect.isFunction(ctl.playCallback)) cbPlay++;
					if (Reflect.isFunction(ctl.loopCallback)) cbLoop++;
					@:privateAccess {
						if (ctl._animations != null)
						{
							for (k => v in ctl._animations)
							{
								animMapEntries++;
								if (!Std.isOfType(v, flixel.animation.FlxAnimation))
								{
									animMapNonFlx++;
									if (samples < 8)
									{
										samples++;
										try
										{
											out.writeString('    _animations["$k"] on note holds a ${Type.getClassName(Type.getClass(v))}\n');
										}
										catch (e:Dynamic) {}
									}
								}
							}
						}
					}
				}
			}
			var parts = [];
			for (k => c in fnKeys) parts.push({k: k, c: c});
			parts.sort((a, b) -> b.c - a.c);
			var allKeysArr = [for (p in parts) '${p.k}=${p.c}'];
			out.writeString('note-extra audit: notes=$notes entries=$entries functionVals=$fnVals fnKeys=[${allKeysArr.slice(0, 12).join(", ")}]\n');
			out.writeString('controller audit: callback=$cbCallback finishCallback=$cbFinish playCallback=$cbPlay loopCallback=$cbLoop animMapEntries=$animMapEntries animMapNonFlxValues=$animMapNonFlx\n');
		}
		catch (e:Dynamic)
		{
			// Diagnostics must never break the game.
		}
		#end
	}

	static function dumpBitmapCache(out:sys.io.FileOutput):Void
	{
		// flixel keeps two private maps; reflection bypasses access checks.
		for (name in ["_cache", "_destroyableCache"])
		{
			var cache:Map<String, flixel.graphics.FlxGraphic> = Reflect.field(flixel.FlxG.bitmap, name);
			if (cache == null) continue;
			var seen = new Map<openfl.display.BitmapData, Bool>();
			var graphics = 0, unique = 0, noBitmap = 0, shared = 0;
			// Float: 90+ cached bitmaps (several 8192x8192) overflow Int at w*h*4.
			var pixelBytes:Float = 0;
			// CPU/GPU residency triage: does the Lime Image (malloc'd RGBA
			// buffer, invisible to GC logs) still exist, and has a GL texture
			// been created?  cpuBytes is the REAL ram held by bitmaps; the
			// pixelBytes sum above is only the w*h*4 theoretical decode size.
			var cpuLive = 0, gpuTex = 0, readableN = 0;
			var cpuBytes:Float = 0;
			var biggest:Array<{key:String, bytes:Int}> = [];
			var cpuBiggest:Array<{key:String, bytes:Int}> = [];
			for (key => g in cache)
			{
				graphics++;
				var bmd:openfl.display.BitmapData = (g == null) ? null : g.bitmap;
				if (bmd == null)
				{
					noBitmap++;
					continue;
				}
				if (seen.exists(bmd))
				{
					shared++;
					continue;
				}
				seen.set(bmd, true);
				var b:Int = bmd.width * bmd.height * 4;
				pixelBytes += b;
				unique++;
				biggest.push({key: key, bytes: b});
				var img:lime.graphics.Image = bmd.image;
				if (img != null && img.buffer != null && img.buffer.data != null)
				{
					cpuLive++;
					var liveBytes:Int = img.buffer.data.length;
					cpuBytes += liveBytes;
					cpuBiggest.push({key: key, bytes: liveBytes});
				}
				if (Reflect.field(bmd, "__texture") != null) gpuTex++;
				if (bmd.readable) readableN++;
			}
			biggest.sort((a, b) -> b.bytes - a.bytes);
			// Print in MB: hxcpp renders integral Floats through an Int32 cast,
			// so raw byte counts above 2^31 print as negative garbage.
			out.writeString('bitmapcache[$name] graphics=$graphics uniqueBitmaps=$unique pixelBytes=${Math.floor(pixelBytes / 1048576)}MB cpuLive=$cpuLive/${unique + noBitmap} cpuBytes=${Math.floor(cpuBytes / 1048576)}MB gpuTextures=$gpuTex readable=$readableN noBitmap=$noBitmap sharedRefs=$shared\n');
			var show:Int = biggest.length < 12 ? biggest.length : 12;
			for (i in 0...show)
				out.writeString('  bitmap "${biggest[i].key}" ~${biggest[i].bytes} bytes (w*h*4)\n');
			// Bitmaps whose CPU pixel buffer is still alive: cpuBytes>0 while
			// gpuTextures>0 and cpuLive>0 means some took the LAZY upload path
			// (getTexture) instead of toHardware, and readable=true kept the
			// ram copy.  List the biggest offenders.
			cpuBiggest.sort((a, b) -> b.bytes - a.bytes);
			var showCpu:Int = cpuBiggest.length < 8 ? cpuBiggest.length : 8;
			for (i in 0...showCpu)
				out.writeString('  cpu-live "${cpuBiggest[i].key}" ~${cpuBiggest[i].bytes} bytes (actual buffer)\n');
		}
	}

	static function dumpAssetCache(out:sys.io.FileOutput):Void
	{
		var cache:Dynamic = openfl.Assets.cache;
		if (cache == null) return;

		var bdMap:Map<String, openfl.display.BitmapData> = Reflect.field(cache, "bitmapData");
		if (bdMap != null)
		{
			var seen = new Map<openfl.display.BitmapData, Bool>();
			var bytes = 0, count = 0;
			for (k => bmd in bdMap)
			{
				if (bmd == null || seen.exists(bmd)) continue;
				seen.set(bmd, true);
				bytes += bmd.width * bmd.height * 4;
				count++;
			}
			out.writeString('assetcache bitmapData entries=${Lambda.count(bdMap)} unique=$count pixelBytes=$bytes\n');
		}

		var sndMap:Map<String, openfl.media.Sound> = Reflect.field(cache, "sound");
		if (sndMap != null)
		{
			var samples = 0, buffers = 0, noData = 0;
			for (k => snd in sndMap)
			{
				if (snd == null) continue;
				var buf:Dynamic = Reflect.field(snd, "__buffer");
				if (buf == null)
				{
					noData++;
					continue;
				}
				var data:Dynamic = Reflect.field(buf, "data");
				if (data != null && data.length != null)
				{
					samples += (data.length : Int);
					buffers++;
				}
			}
			out.writeString('assetcache sound entries=${Lambda.count(sndMap)} withSamples=$buffers sampleFloats=$samples (~${samples * 4} bytes) noBuffer=$noData\n');
		}

		var fontMap:Map<String, Dynamic> = Reflect.field(cache, "font");
		if (fontMap != null)
			out.writeString('assetcache font entries=${Lambda.count(fontMap)}\n');
	}

	static function dumpAudio(out:sys.io.FileOutput):Void
	{
		// Active sound objects hold the decoded PCM (Sound.__buffer.data, a
		// UInt8Array on cpp).  Music + FlxG.sound.list covers inst/vocals/SFX
		// and FlxSoundData instances; these land in the GC large pool.
		var total:Float = 0, buffers = 0, noBuffer = 0;
		var biggest:Array<{tag:String, bytes:Int}> = [];

		function probe(tag:String, snd:flixel.sound.FlxSound):Void
		{
			if (snd == null) return;
			var sndData:Dynamic = Reflect.field(snd, "data");
			// FlxSoundData holds its AudioBuffer directly (.buffer); the plain
			// FlxSound path is Sound.__buffer.  Try both.
			var buf:Dynamic = sndData != null ? Reflect.field(sndData, "buffer") : null;
			if (buf == null)
			{
				var sound:openfl.media.Sound = Reflect.field(sndData, "_sound");
				if (sound != null) buf = Reflect.field(sound, "__buffer");
			}
			if (buf == null)
			{
				var sndObj:Dynamic = Reflect.field(snd, "_sound");
				if (sndObj != null) buf = Reflect.field(sndObj, "__buffer");
			}
			if (buf == null)
			{
				noBuffer++;
				return;
			}
			var data:Dynamic = Reflect.field(buf, "data");
			if (data == null || data.length == null)
			{
				noBuffer++;
				return;
			}
			var b:Int = (data.length : Int);
			total += b;
			buffers++;
			biggest.push({tag: tag, bytes: b});
		}

		probe("music", flixel.FlxG.sound.music);
		var list = flixel.FlxG.sound.list;
		if (list != null)
		{
			var members:Array<Dynamic> = Reflect.field(list, "members");
			if (members != null)
			{
				for (i in 0...members.length)
				{
					var s:Dynamic = members[i];
					if (s != null) probe('list[$i]', s);
				}
			}
		}
		biggest.sort((a, b) -> b.bytes - a.bytes);
		// MB, not raw bytes - hxcpp truncates integral Floats via Int32.
		out.writeString('audio sounds=$buffers sampleBytes=${Math.floor(total / 1048576)}MB noBuffer=$noBuffer\n');
		var show:Int = biggest.length < 8 ? biggest.length : 8;
		for (i in 0...show)
			out.writeString('  audio ${biggest[i].tag} ~${biggest[i].bytes} bytes\n');
	}
}
