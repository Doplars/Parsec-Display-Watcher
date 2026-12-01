var args = WScript.Arguments;
if (args.length < 2 || args.length > 3) {
    WScript.Quit(2);
}

var shell = new ActiveXObject("WScript.Shell");
var command = '"' + args.Item(0) + '" -NoLogo -NoProfile -NonInteractive' +
    ' -ExecutionPolicy RemoteSigned -File "' + args.Item(1) + '"';
if (args.length === 3) {
    command += ' -LogPath "' + args.Item(2) + '"';
}
WScript.Quit(shell.Run(command, 0, true));
