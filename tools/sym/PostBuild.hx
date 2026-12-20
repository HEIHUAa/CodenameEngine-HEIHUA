// PostBuild.hx -- runs after `lime build <target>` (see <postbuild> in project.xml).
//
// Rebuilds crash.sym from the freshly linked binary plus its native debug info.
//
// Per-platform extractor contract -- adding a platform means four steps:
//   1. put the extractor implementation in tools/sym/<platform>/; its build
//      product goes into tools/bin/<platform>/;
//   2. speak the CLI:  extractor <binary> <out.dump> [searchDir...]
//      and the dump format (shared by every platform, consumed by MakeSym.hx):
//        F <rva> <demangled name>
//        L <rva> <line> <cpp path relative to src>
//   3. exit 6 means "environment dependency missing" (not a bug); any other
//      non-zero exit means no dump was produced;
//   4. add a case in main() below. MakeSym.hx and the dump format stay shared.
//
// The runtime side shares the same idea: source/funkin/backend/system/crash/
// csym_common.h holds the platform-neutral C++ (crash.sym table, the MakeSym
// mirror prettification, HXLINE() line mapping); each NativeCrash<Platform>
// class only adds its platform-specific unwinding and symbol queries, so a new
// runtime is one class plus a case in CrashHandler/NativeCrash dispatch.
//
//   Windows (implemented here): tools/sym/windows/pdb_dump.cpp, dbghelp reads
//     <build>/windows/obj/engine.pdb (HXCPP_PDB_FILE).
//   Linux/macOS (future): GCC/Clang emit DWARF into the ELF/Mach-O, so an
//     extractor around llvm-dwarfdump / addr2line / libdwarf speaking the same
//     dump format slots straight in; runtime side is NativeCrashPosix (todo).
//
// Rules:
//   * Windows hosts only for now, and only when a Windows build actually relinked.
//   * Any failure is reported but never fails the build: lime ignores the exit
//     code of postbuild commands (CommandHelper.executeCommands), and we exit 0.
//   * Keeping this step in project.xml means plain `lime build windows` works,
//     not just the local build-low.bat wrapper.
import sys.FileSystem;
import sys.io.File;

class PostBuild {
	static function main() {
		if (Sys.getEnv("NO_SYM") == "1") return; // fast iteration escape hatch
		try {
			switch (Sys.systemName()) {
				case "Windows": runWindows();
				// Future DWARF platforms: implement the extractor under
				// tools/sym/<platform>/ per the contract above, then add a case.
			}
		} catch (e:Dynamic) {
			Sys.println("[crash.sym] skipped: " + Std.string(e));
		}
	}

	// Windows: exe + engine.pdb --(tools/bin/windows/pdb_dump.exe)--> dump --(MakeSym)--> crash.sym
	static function runWindows() {
		var root = Sys.getCwd();
		while (root.length > 1 && (root.charAt(root.length - 1) == "/" || root.charAt(root.length - 1) == "\\"))
			root = root.substr(0, root.length - 1);
		var exe = findNewestExe(root);
		if (exe == null) return; // no Windows build in this project

		var binDir = haxe.io.Path.directory(exe);            // <build>/windows/bin
		var winDir = haxe.io.Path.directory(binDir);         // <build>/windows
		var objDir = winDir + "/obj";
		var pdb = objDir + "/engine.pdb";
		var sym = binDir + "/crash.sym";

		if (!FileSystem.exists(pdb)) {
			return; // build without debugging info, nothing to extract
		}
		// Link skipped (or crash.sym already refreshed after this exe) -> done.
		if (FileSystem.exists(sym) && FileSystem.stat(sym).mtime.getTime() >= FileSystem.stat(exe).mtime.getTime()) {
			return;
		}

		var tool = root + "/tools/bin/windows/pdb_dump.exe";
		if (!ensurePdbDump(root, tool)) {
			Sys.println("[crash.sym] tools/bin/windows/pdb_dump.exe missing and could not be built, skipped");
			return;
		}
		var srcDir = objDir + "/src";
		if (!FileSystem.exists(srcDir)) {
			Sys.println("[crash.sym] generated sources missing, skipped");
			return;
		}

		// No copy: the exe's debug directory already points at this pdb, and the
		// obj folder is passed as a fallback search path below.
		var dump = objDir + "/engine_dump.txt";
		Sys.println("[crash.sym] reading " + pdb);
		var code = Sys.command(tool, [exe, dump, objDir]);
		if (code == 6) {
			// pdb_dump already printed the details; give the short version here too
			Sys.println("[crash.sym] dbghelp.dll missing -> crash.sym NOT refreshed.");
			Sys.println("[crash.sym] drop a 64-bit dbghelp.dll into tools/bin/windows/ (next to pdb_dump.exe),");
			Sys.println("[crash.sym] or install the Windows SDK's Debugging Tools, then rebuild.");
			return;
		}
		if (code != 0 || !FileSystem.exists(dump)) {
			Sys.println("[crash.sym] pdb dump failed (code " + code + "), skipped");
			return;
		}

		var haxeExe = "haxe"; // build machines always have it on PATH
		Sys.println("[crash.sym] building crash.sym");
		if (Sys.command(haxeExe, ["-cp", root + "/tools/sym", "--run", "MakeSym", dump, srcDir, exe, sym]) != 0) {
			Sys.println("[crash.sym] MakeSym failed, skipped");
			return;
		}

		// drop the dump (100+ MB); rebuilt from the pdb next time
		delete(dump);
		if (FileSystem.exists(sym)) {
			Sys.println("[crash.sym] ready: " + sym + " (" + Std.int(FileSystem.stat(sym).size / 1024) + " KB)");
		}
	}

	// Newest CodenameEngine.exe among export/<name>/windows/bin and latest/windows/bin.
	static function findNewestExe(root:String):String {
		var cands = [];
		var exportDir = root + "/export";
		if (FileSystem.exists(exportDir)) {
			for (name in FileSystem.readDirectory(exportDir)) {
				var exe = exportDir + "/" + name + "/windows/bin/CodenameEngine.exe";
				if (FileSystem.exists(exe)) cands.push(exe);
			}
		}
		var latest = root + "/latest/windows/bin/CodenameEngine.exe";
		if (FileSystem.exists(latest)) cands.push(latest);

		var best = null;
		var bestTime = -1.0;
		for (c in cands) {
			var t = FileSystem.stat(c).mtime.getTime();
			if (t > bestTime) {
				bestTime = t;
				best = c;
			}
		}
		return best;
	}

	static function delete(path:String) {
		if (FileSystem.exists(path)) FileSystem.deleteFile(path);
	}

	// pdb_dump.exe is a build product, never committed: compile it on demand the
	// first time a build runs on a fresh clone. No-op when present and current.
	// Also pulls dbghelp.dll out of System32 (it is not redistributable).
	static function ensurePdbDump(root:String, exe:String):Bool {
		var src = root + "/tools/sym/windows/pdb_dump.cpp";
		if (!FileSystem.exists(src)) return FileSystem.exists(exe);

		if (FileSystem.exists(exe)
			&& FileSystem.stat(exe).mtime.getTime() >= FileSystem.stat(src).mtime.getTime())
			return true;

		var vcvars = findVcvars();
		if (vcvars == null) {
			Sys.println("[crash.sym] cannot locate vcvars64.bat, skipping pdb_dump.exe build");
			return FileSystem.exists(exe);
		}

		addMissingFolders(root + "/tools/bin/windows");
		var dbghelp = root + "/tools/bin/windows/dbghelp.dll";
		if (!FileSystem.exists(dbghelp)) {
			final sys32 = Sys.getEnv("SystemRoot") + "/System32/dbghelp.dll";
			try if (FileSystem.exists(sys32)) File.copy(sys32, dbghelp) catch (_) {}
		}

		Sys.println("[crash.sym] building tools/bin/windows/pdb_dump.exe ...");
		// inside a real batch file the vcvars quoting survives, unlike passing
		// the whole chain through Sys.command (the eval interpreter mangles it)
		File.saveContent(root + "/tools/sym/windows/_pdbdump_build.bat",
			'@echo off\r\n'
			+ 'call "' + StringTools.replace(vcvars, "/", "\\") + '" >nul 2>&1\r\n'
			+ 'cd /d "' + StringTools.replace(root, "/", "\\") + '"\r\n'
			+ 'cl /nologo /O2 /EHsc /Fe:tools\\bin\\windows\\pdb_dump.exe /Fo:tools\\bin\\windows\\pdb_dump.obj tools\\sym\\windows\\pdb_dump.cpp\r\n');
		final ok = Sys.command("cmd", ["/c", root + "\\tools\\sym\\windows\\_pdbdump_build.bat"]);
		try FileSystem.deleteFile(root + "/tools/sym/windows/_pdbdump_build.bat") catch (_) {}
		try FileSystem.deleteFile(root + "/tools/bin/windows/pdb_dump.obj") catch (_) {}
		if (ok == 0 && FileSystem.exists(exe)) {
			Sys.println("[crash.sym] pdb_dump.exe built.");
			return true;
		}
		Sys.println("[crash.sym] pdb_dump build failed; crash.sym extraction will be skipped");
		return false;
	}

	// locates vcvars64.bat WITHOUT spawning a process: the eval interpreter's
	// Process/System.command cannot handle the spaced exe path of vswhere.exe.
	// Checks VSINSTALLDIR, the common install layouts, and every drive root.
	static function findVcvars():Null<String> {
		final bases:Array<String> = [];
		for (env in ["VSINSTALLDIR", "ProgramFiles(x86)", "ProgramFiles"]) {
			var v = Sys.getEnv(env);
			if (v == null || v == "") continue;
			while (v.length > 0 && (v.charAt(v.length - 1) == "/" || v.charAt(v.length - 1) == "\\"))
				v = v.substr(0, v.length - 1);
			if (v != "") bases.push(v);
		}
		// VSINSTALLDIR (set by a Developer Command Prompt) is the edition folder.
		for (b in bases) {
			final direct = '$b/VC/Auxiliary/Build/vcvars64.bat';
			if (FileSystem.exists(direct)) return direct;
		}
		// Install folders use the release year for VS 2017-2022 ("2022", "2019")
		// and the major version for VS 2026+ ("18"); enumerate instead of guessing.
		for (d in ["C", "D", "E", "F", "G", "H", "I", "J"]) bases.push('$d:');
		for (b in bases) {
			final root = '$b/Microsoft Visual Studio';
			if (!FileSystem.exists(root) || !FileSystem.isDirectory(root)) continue;
			final versions = try FileSystem.readDirectory(root) catch (_:Dynamic) [];
			for (ver in versions) {
				final verDir = '$root/$ver';
				if (!FileSystem.isDirectory(verDir)) continue;
				final editions = try FileSystem.readDirectory(verDir) catch (_:Dynamic) [];
				for (ed in editions) {
					final p = '$verDir/$ed/VC/Auxiliary/Build/vcvars64.bat';
					if (FileSystem.exists(p)) return p;
				}
			}
		}
		return null;
	}

	static function addMissingFolders(path:String) {
		var current = "";
		for (folder in path.split("/")) {
			current += folder + "/";
			if (!FileSystem.exists(current)) FileSystem.createDirectory(current);
		}
	}
}
