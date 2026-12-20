// MakeSym.hx -- build crash.sym from an extractor dump + the generated C++ sources.
//
//   haxe -cp tools/sym --run MakeSym <dump.txt> <generated src dir> <exe> <out crash.sym>
//
// Input dump format (the cross-platform extractor contract, see PostBuild.hx;
// current producers: tools/sym/windows/pdb_dump.cpp, future DWARF extractors
// in tools/sym/<platform>/):
//   F <rva> <demangled name>
//   L <rva> <cpp line> <cpp path relative to src>
//
// Output (little endian):
//   u32 magic "CSY2", u32 fnCount, u32 lnCount, u32 poolSize,
//   u32 exeTimeDateStamp, u32 exeSizeOfImage
//   fn: rva, nameOff            (sorted by rva, exact-match lookup)
//   ln: rva, line, fileOff      (sorted by rva; line 0 = unmapped boundary)
//   pool: NUL terminated strings
using StringTools;

import sys.io.FileSeek;

class MakeSym {
	static inline var MAGIC = 0x32535943; // "CSY2"

	static function readU32LE(f:sys.io.FileInput):Int {
		var b0 = f.readByte();
		var b1 = f.readByte();
		var b2 = f.readByte();
		var b3 = f.readByte();
		return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
	}

	static var pool = new haxe.ds.StringMap<Int>();
	static var poolBytes = new haxe.io.BytesBuffer();

	static function intern(s:String):Int {
		var off = pool.get(s);
		if (off != null) return off;
		off = poolBytes.length;
		pool.set(s, off);
		poolBytes.add(haxe.io.Bytes.ofString(s));
		poolBytes.addByte(0);
		return off;
	}

	// PlayState_obj::update  ->  PlayState.update
	static function normPath(p:String):String {
		p = p.split("\\").join("/");
		var i = p.indexOf("/std/");
		if (i >= 0) return "std/" + p.substr(i + 5);
		var j = p.indexOf("/source/");
		if (j >= 0) return p.substr(j + 8);
		if (p.length > 2 && p.charAt(1) == ":") return p.substr(p.lastIndexOf("/") + 1);
		return p;
	}

	// gencpp emits several shapes; keep only "Class.method":
	//   funkin::game::PlayState_obj::update                  (the usual one)
	//   util::ZNPList<ZPP_InteractionGroup>::add             (template args)
	//   modules::__CrashOverlay_objonFrame                   (class+method glued)
	//   imgui::ImGuiTabBarFlags_HSC_obj_sMarkStatics         (class+static glued)
	//   Class::_hx_isInstanceOf                              (Haxe internal prefix)
	//   EventPhase_HSC::__Create                             (shadow class suffix)
	static function prettyName(raw:String):String {
		loadSourceMethods();
		var s = stripTemplates(raw);

		var parts = s.split("::");
		var method = parts.pop();
		var cls = parts.length > 0 ? parts[parts.length - 1] : "";
		// namespace as dbghelp prints it; matches the Haxe package in practice
		var pkg = parts.length > 1 ? parts.slice(0, parts.length - 1).join(".") : "";

		// "ImGuiTabBarFlags_HSC_obj_sMarkStatics" -- class and static field glued
		var glued = ~/^(.+)_obj_([A-Za-z_]\w*)$/;
		if (glued.match(method)) {
			cls = glued.matched(1);
			method = glued.matched(2);
		}

		// "__CrashOverlay_objonFrame" -- class and method glued without separator
		var packed = ~/^__(.+)_obj([A-Za-z_]\w*)$/;
		if (packed.match(method)) {
			cls = packed.matched(1);
			method = packed.matched(2);
		}

		method = stripDecoration(method);
		cls = stripDecoration(cls);

		if (cls == "" || cls == method) return method;

		var clsCands = spellings(cls);
		var methodCands = spellings(method);

		if (sourceMethodsReady) {
			// 1. exact package match -- no ambiguity at all
			if (pkg != "") {
				for (c in clsCands) for (m in methodCands) {
					var f = pkg + "." + c + "." + m;
					if (sourceMethods.exists(f)) return displayName(f);
				}
			}
			// 2. package-less match (namespace and package can differ, e.g. sys)
			for (c in clsCands) for (m in methodCands) {
				var short = c + "." + m;
				if (shortMethods.exists(short)) return short;
			}
		}
		// nothing matched: use the most stripped form, which is what gencpp wrapped
		return clsCands[clsCands.length - 1] + "." + methodCands[methodCands.length - 1];
	}

	// "__hx_and" -> ["__hx_and", "hx_and", "and"]; "setVisible_dyn" ->
	// ["setVisible_dyn", "setVisible"]. These are the decorations hxcpp adds on
	// top of a real name. Only spellings are enumerated -- whether a name is real
	// is still decided by sourceMethods.
	static function spellings(name:String):Array<String> {
		var out = [name];
		var cur = name;
		var guard = 0;
		while (guard++ < 12) {
			var next:Null<String> = null;
			if (cur.startsWith("__")) next = cur.substr(2);
			else if (cur.startsWith("_hx_")) next = cur.substr(4);
			else if (cur.startsWith("hx_")) next = cur.substr(3);
			else if (cur.startsWith("HX_SUPER__")) next = cur.substr(10);
			else if (cur.startsWith("_HX_SUPER__")) next = cur.substr(11);
			else if (cur.endsWith("_dyn")) next = cur.substr(0, cur.length - 4);
			else if (cur.endsWith("_Impl")) next = cur.substr(0, cur.length - 5);
			if (next == null || next == cur || next.length == 0) break;
			out.push(next);
			cur = next;
		}
		return out;
	}

	// Method names exactly as written in the Haxe source, dumped by
	// Macros.dumpSourceMethods on every cpp build. This is ground truth: a name
	// found here is real, anything else carrying a __ prefix was generated by
	// hxcpp. No guessing, and new methods are covered automatically.
	static var sourceMethods:haxe.ds.StringMap<Bool>;   // full: pkg.Class.method
	static var shortMethods:haxe.ds.StringMap<Bool>;    // short: Class.method
	static var shortCount:haxe.ds.StringMap<Int>;       // short -> how many packages
	static var sourceMethodsReady:Bool = false;

	static function loadSourceMethods() {
		if (sourceMethods != null) return;
		sourceMethods = new haxe.ds.StringMap<Bool>();
		shortMethods = new haxe.ds.StringMap<Bool>();
		shortCount = new haxe.ds.StringMap<Int>();
		var path = Sys.getCwd() + "/tools/sym/source-methods.txt";
		if (!sys.FileSystem.exists(path)) return;
		sourceMethodsReady = true;
		for (line in sys.io.File.getContent(path).split("\n")) {
			line = StringTools.trim(line);
			if (line.length == 0 || line.charAt(0) == "#") continue;
			sourceMethods.set(line, true);
			var short = lastTwo(line);
			shortMethods.set(short, true);
			shortCount.set(short, (shortCount.exists(short) ? shortCount.get(short) : 0) + 1);
		}
	}

	// "openfl.display.Stage.update" -> "Stage.update"
	static function lastTwo(f:String):String {
		var i = f.lastIndexOf(".");
		if (i <= 0) return f;
		var j = f.lastIndexOf(".", i - 1);
		return j < 0 ? f : f.substr(j + 1);
	}

	// short normally; full path only when the short name is ambiguous
	static function displayName(full:String):String {
		var short = lastTwo(full);
		if (shortCount.exists(short) && shortCount.get(short) > 1) return full;
		return short;
	}

	// strips _hx_ / __hx_ / _HX_SUPER__ / _obj / _HSC / _HSX, but never a leading
	// __ : whether that one is real is decided by sourceMethods, not here.
	static function stripDecoration(name:String):String {
		var guard = 0;
		var changed = true;
		while (changed && guard++ < 8) {
			changed = false;

			if (name.startsWith("_hx_")) { name = name.substr(4); changed = true; }
			// "hx___onLimeRender": the _obj split left "hx_" + "__onLimeRender"
			if (name.length > 3 && name.startsWith("hx_") && name.charAt(3) == "_") { name = name.substr(3); changed = true; }
			if (name.startsWith("_HX_SUPER__")) { name = name.substr(11); changed = true; }

			var mid = name.indexOf("__hx_");
			if (mid > 0) { name = name.substr(0, mid) + name.substr(mid + 5); changed = true; }

			if (name.endsWith("_obj")) { name = name.substr(0, name.length - 4); changed = true; }
			if (name.endsWith("_HSC") || name.endsWith("_HSX")) { name = name.substr(0, name.length - 4); changed = true; }
		}
		// "ByteArray_Impl_" -> "ByteArray_Impl" after _obj removal
		while (name.length > 1 && name.charAt(name.length - 1) == "_") name = name.substr(0, name.length - 1);
		return name;
	}

	// removes <...> including nesting; stray brackets from mangled template names
	static function stripTemplates(s:String):String {
		var re = ~/<[^<>]*>/g;
		var guard = 0;
		while (re.match(s) && guard++ < 12) s = re.replace(s, "");
		return s.split("<").join("").split(">").join("");
	}

	static function main() {
		var args = Sys.args();
		if (args.length < 4) {
			Sys.println("usage: MakeSym <pdbDump.txt> <generated src dir> <exe> <out crash.sym>");
			Sys.exit(1);
		}
		var dumpPath = args[0], srcDir = args[1], exePath = args[2], outPath = args[3];

		// exe identity stored in the sym header; the runtime rejects a table
		// built for a different link instead of resolving wrong names
		var exeStamp = 0;
		var exeImageSize = 0;
		try {
			var ef = sys.io.File.read(exePath, true);
			ef.seek(0x3C, SeekBegin);
			var peOff = readU32LE(ef);
			ef.seek(peOff + 8, SeekBegin);
			exeStamp = readU32LE(ef);
			ef.seek(peOff + 80, SeekBegin);
			exeImageSize = readU32LE(ef);
			ef.close();
		} catch (e:Dynamic) {
			Sys.println("[crash.sym] could not read exe identity: " + e);
			Sys.exit(2);
		}

		// ---- read dump ----
		var fnRva = new Array<Int>();
		var fnName = new Array<String>();
		var lnRva = new Array<Int>();
		var lnLine = new Array<Int>();
		var lnFile = new Array<String>();

		var fin = sys.io.File.read(dumpPath, false);
		try {
			while (true) {
				var line = fin.readLine();
				if (line.length < 3) continue;
				var kind = line.charAt(0);
				if (kind == "F") {
					var sp = line.indexOf(" ", 2);
					fnRva.push(Std.parseInt(line.substr(2, sp - 2)));
					fnName.push(line.substr(sp + 1));
				} else if (kind == "L") {
					var a = line.indexOf(" ", 2);
					var b = line.indexOf(" ", a + 1);
					lnRva.push(Std.parseInt(line.substr(2, a - 2)));
					lnLine.push(Std.parseInt(line.substr(a + 1, b - a - 1)));
					lnFile.push(line.substr(b + 1));
				}
			}
		} catch (e:haxe.io.Eof) {}

		// ---- map cpp file -> .hx name, and cpp line -> hx line ----
		// Only the lines referenced by the dump are needed; scan each file once.
		var needLines = new haxe.ds.StringMap<haxe.ds.IntMap<Bool>>();
		for (i in 0...lnFile.length) {
			var f = lnFile[i];
			var m = needLines.get(f);
			if (m == null) needLines.set(f, m = new haxe.ds.IntMap<Bool>());
			m.set(lnLine[i], true);
		}

		var hxOfCpp = new haxe.ds.StringMap<String>();
		var cppLineToHx = new haxe.ds.StringMap<haxe.ds.IntMap<Int>>();

		// index every .cpp under srcDir by relative path (the dump now carries
		// the path relative to src) with a basename fallback for older dumps
		var byBase = new haxe.ds.StringMap<Array<String>>();
		var byRel = new haxe.ds.StringMap<String>();
		function walk(dir:String, relBase:String) {
			for (e in sys.FileSystem.readDirectory(dir)) {
				var p = dir + "/" + e;
				var rel = relBase == "" ? e : relBase + "/" + e;
				if (sys.FileSystem.isDirectory(p)) walk(p, rel);
				else if (e.endsWith(".cpp")) {
					if (!byBase.exists(e)) byBase.set(e, []);
					byBase.get(e).push(p);
					byRel.set(rel, p);
				}
			}
		}
		walk(srcDir, "");

		var hxLineRe = ~/HXLINE\(\s*([0-9]+)\)/;
		var hxDlinRe = ~/HXDLIN\(\s*([0-9]+)\)/;
		var frameRe = ~/HX_LOCAL_STACK_FRAME\([^,]+,"[^"]*","[^"]*",[^,]*,"[^"]*","([^"]*)"/;
		var defineRe = ~/HX_DEFINE_STACK_FRAME\([^,]+,"[^"]*","[^"]*",[^,]*,"[^"]*","([^"]*)"/;

		for (cpp in needLines.keys()) {
			var key = cpp.split("\\").join("/");
			var path:Null<String> = byRel.exists(key) ? byRel.get(key) : null;
			if (path == null) {
				var base = key.substr(key.lastIndexOf("/") + 1);
				var cands = byBase.get(base);
				if (cands == null) continue;
				path = cands[0];
				if (cands.length > 1) {
					var newest = -1.0;
					for (c in cands) {
						var t = sys.FileSystem.stat(c).mtime.getTime();
						if (t > newest) { newest = t; path = c; }
					}
				}
			}
			var lines = new Array<String>();
			var f = sys.io.File.read(path, false);
			try {
				while (true) lines.push(f.readLine());
			} catch (e:haxe.io.Eof) {}
			f.close();

			var hxName:Null<String> = null;
			for (text in lines) if (frameRe.match(text)) { hxName = frameRe.matched(1); break; }
			if (hxName == null)
				for (text in lines) if (defineRe.match(text)) { hxName = defineRe.matched(1); break; }

			// map each wanted generated line to the nearest HXLINE at or above it
			// (same 5-line back scan as the runtime PDB path)
			var map = new haxe.ds.IntMap<Int>();
			var wanted = needLines.get(cpp);
			for (n in wanted.keys()) {
				if (n < 1 || n > lines.length) continue;
				for (back in 0...5) {
					var idx = n - 1 - back;
					if (idx < 0) break;
					var text = lines[idx];
					var v = 0;
					if (hxLineRe.match(text)) v = Std.parseInt(hxLineRe.matched(1));
					else if (hxDlinRe.match(text)) v = Std.parseInt(hxDlinRe.matched(1));
					if (v > 0) { map.set(n, v); break; }
				}
			}

			// Prefer the name gencpp recorded in the stack frame macros, but it
			// comes in several shapes (bare name, project-relative, absolute
			// haxe std path). Normalise to a project-relative path.
			var rel = path.substr(srcDir.length + 1).split("\\").join("/");
			var fallback = (rel.endsWith(".cpp") ? rel.substr(0, rel.length - 4) : rel) + ".hx";
			if (hxName == null) hxName = fallback;
			else if (hxName.indexOf("/") < 0 && hxName.indexOf("\\") < 0) hxName = fallback;
			else hxName = normPath(hxName);
			hxOfCpp.set(cpp, hxName);
			cppLineToHx.set(cpp, map);
		}

		// ---- build output tables ----
		var fnOut = new Array<{rva:Int, off:Int}>();
		var seen = new haxe.ds.IntMap<Bool>();
		for (i in 0...fnRva.length) {
			var raw = fnName[i];
			// skip compiler-generated junk: static initialisers, operators, literals
			// (local closures carry backticks too; those are real Haxe frames and
			// are kept so Closure_N.run resolves in crash.sym mode)
			var isClosure = raw.indexOf("_hx_Closure_") >= 0;
			if (raw.indexOf("`") >= 0 && !isClosure) continue;
			if (raw.indexOf("initializer for") >= 0) continue;
			// hxcpp dynamic wrapper stubs (...::__Class_objmethod): keep the RVA
			// as a "?" sentinel so range lookups do not cross into them, but do
			// not show a name -- /OPT:ICF can fold stubs of different classes
			// to one address, which makes the symbol name misleading
			var glued = raw.indexOf("::__");
			if (glued >= 0 && raw.substr(glued + 2).indexOf("_obj") >= 0) {
				if (!seen.exists(fnRva[i])) {
					seen.set(fnRva[i], true);
					fnOut.push({rva: fnRva[i], off: intern("?")});
				}
				continue;
			}
			if (seen.exists(fnRva[i])) continue;        // /OPT:ICF folded duplicates
			seen.set(fnRva[i], true);
			fnOut.push({rva: fnRva[i], off: intern(prettyName(raw))});
		}
		fnOut.sort(function(a, b) return a.rva - b.rva);

		var lnOut = new Array<{rva:Int, line:Int, off:Int}>();
		for (i in 0...lnRva.length) {
			var map = cppLineToHx.get(lnFile[i]);
			var hxLine:Null<Int> = map != null ? map.get(lnLine[i]) : null;
			if (hxLine == null) {
				// keep the PDB line boundary with line 0 so a pc in this range
				// does not fall back to an older line entry in the same function
				lnOut.push({rva: lnRva[i], line: 0, off: 0});
			} else {
				lnOut.push({rva: lnRva[i], line: hxLine, off: intern(hxOfCpp.get(lnFile[i]))});
			}
		}
		lnOut.sort(function(a, b) {
			if (a.rva != b.rva) return a.rva - b.rva;
			return a.line - b.line;
		});

		// ---- write ----
		var out = new haxe.io.BytesBuffer();
		out.addInt32(MAGIC);
		out.addInt32(fnOut.length);
		out.addInt32(lnOut.length);
		out.addInt32(poolBytes.length);
		out.addInt32(exeStamp);
		out.addInt32(exeImageSize);
		for (r in fnOut) { out.addInt32(r.rva); out.addInt32(r.off); }
		for (r in lnOut) { out.addInt32(r.rva); out.addInt32(r.line); out.addInt32(r.off); }
		out.add(poolBytes.getBytes());

		sys.io.File.saveBytes(outPath, out.getBytes());
		Sys.println('crash.sym: ${fnOut.length} functions, ${lnOut.length} lines, ' +
			'${Std.int((out.length) / 1024)} KB');
	}
}
