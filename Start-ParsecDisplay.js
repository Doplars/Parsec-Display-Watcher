var args = WScript.Arguments;
if (args.length < 2) {
    WScript.Quit(2);
}

function quoteArg(value) {
    return '"' + value.replace(/(\\*)"/g, '$1$1\\"').replace(/(\\+)$/, '$1$1') + '"';
}

var shell = new ActiveXObject("WScript.Shell");
var command = quoteArg(args.Item(0)) + ' -NoLogo -NoProfile -NonInteractive' +
    ' -ExecutionPolicy RemoteSigned -File ' + quoteArg(args.Item(1));
for (var i = 2; i < args.length; i++) {
    var arg = args.Item(i);
    if (/^-[A-Za-z][A-Za-z0-9]*$/.test(arg)) {
        command += ' ' + arg;
    } else {
        command += ' ' + quoteArg(arg);
    }
}
WScript.Quit(shell.Run(command, 0, true));
