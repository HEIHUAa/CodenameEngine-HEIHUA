package funkin.backend.system;

#if sys
import sys.FileSystem;
final class CommandLineHandler {
	public static function parseCommandLine(cmd:Array<String>) {
		var i:Int = 0;
		while(i < cmd.length) {
			switch(cmd[i]) {
				case null:
					break;
				case "-h" | "-help" | "help":
					Sys.println("------------------------ Codename Engine Command Line help ------------------------");
					Sys.println("-help                                  | Show this help");
					#if MOD_SUPPORT
					Sys.println("-mod [mod name]                        | Load a specific mod");
					Sys.println("-modfolder [path]                      | Sets the mod folder path");
					Sys.println("-addonsfolder [path]                   | Sets the addons folder path");
					#end
					Sys.println("-song [song] [difficulty] [variation]  | Go to PlayState with that song");
					Sys.println("-chart [song] [difficulty] [variation] | Go to Charter with that song");
					Sys.println("-nocolor                               | Disables colors in the terminal");
					Sys.println("-nogpubitmap                           | Forces GPU only bitmaps off");
					Sys.println("-nocwdfix                              | Turns off automatic working directory fix");
					Sys.exit(0);
				#if MOD_SUPPORT
				case "-m" | "-mod" | "-currentmod":
					i++;
					var arg = cmd[i];
					if (arg == null) {
						Sys.println("[ERROR] You need to specify the mod name");
						Sys.exit(1);
					} else {
						Main.modToLoad = arg.trim();
					}
				case "-modfolder":
					i++;
					var arg = cmd[i];
					if (arg == null) {
						Sys.println("[ERROR] You need to specify the mod folder path");
						Sys.exit(1);
					} else if (FileSystem.exists(arg)) {
						funkin.backend.assets.ModsFolder.modsPath = arg;
					} else {
						Sys.println('[ERROR] Mod folder at "${arg}" does not exist.');
						Sys.exit(1);
					}
				case "-addonsfolder":
					i++;
					var arg = cmd[i];
					if (arg == null) {
						Sys.println("[ERROR] You need to specify the addon folder path");
						Sys.exit(1);
					} else if (FileSystem.exists(arg)) {
						funkin.backend.assets.ModsFolder.addonsPath = arg;
					} else {
						Sys.println('[ERROR] Addons folder at "${arg}" does not exist.');
						Sys.exit(1);
					}
				#end
				case "-song":
					i++;
					var arg = cmd[i];
					if (arg == null) {
						Sys.println("[ERROR] You need to specify the song name");
						Sys.exit(1);
					} else {
						Main.goToSong = arg;
						if ((arg = cmd[i + 1]).charAt(0) != "-") {
							i++;
							Main.goToDifficulty = arg;
							if ((arg = cmd[i + 1]).charAt(0) != "-") {
								i++;
								Main.goToVariation = arg;
							}
						}
					}
				case "-chart":
					i++;
					var arg = cmd[i];
					if (arg == null) {
						Sys.println("[ERROR] You need to specify the song name");
						Sys.exit(1);
					} else {
						Main.goToSong = arg;
						Main.goToCharter = true;
						if ((arg = cmd[i + 1]).charAt(0) != "-") {
							i++;
							Main.goToDifficulty = arg;
							if ((arg = cmd[i + 1]).charAt(0) != "-") {
								i++;
								Main.goToVariation = arg;
							}
						}
					}
				case "-nocolor":
					Main.noTerminalColor = true;
				#if HXCPP_GC_TEST
				case "-crashtest":
					// GC crash-repro harness: clearMajor() every 5 seconds.
					funkin.backend.system.GCEngine.crashTest = true;
				case "-bgfull":
					// Background stress mode: no auto-pause, no focus throttle.
					funkin.backend.system.GCEngine.bgFullSpeed = true;
				case "-gcballoon":
					// Deterministic frag-finish crash repro: balloon + shrink +
					// allocation storm, looping.
					funkin.backend.system.GCEngine.balloonTest = true;
				case "-gcballoonmain":
					// Same, but without the worker thread: bisects whether the
					// crash needs concurrent mutators.
					funkin.backend.system.GCEngine.balloonTest = true;
					funkin.backend.system.GCEngine.balloonMainOnly = true;
				#end
				case "-gccensus":
					// Object-graph census: periodic GcCensus.dump -> gc_census.log
					// (per-class live table + blob cache sums).  One extra full
					// collect per dump; diagnostics only, never in normal play.
					funkin.backend.system.GcCensus.enabled = true;
				case "-nogpubitmap":
					Main.forceGPUOnlyBitmapsOff = true;
				case "-nocwdfix":
					Main.noCwdFix = true;
				case "-livereload":
					// do nothing
				case "-v" | "-verbose" | "--verbose":
					Main.verbose = true;
				default:
					Sys.println('Unknown command "${cmd[i]}"');
			}
			i++;
		}
	}
}
#end