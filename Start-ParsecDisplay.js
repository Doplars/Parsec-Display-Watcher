var args = WScript.Arguments;
if (args.length < 2) {
    WScript.Quit(2);
}

var shell = new ActiveXObject("WScript.Shell");
var command = '"' + args.Item(0) + '" -NoLogo -NoProfile -NonInteractive' +
    ' -ExecutionPolicy RemoteSigned -File "' + args.Item(1) + '"';
for (var i = 2; i < args.length; i++) {
    var arg = args.Item(i);
    if (arg.charAt(0) === '-') {
        command += ' ' + arg;
    } else {
        command += ' "' + arg + '"';
    }
}
WScript.Quit(shell.Run(command, 0, true));
