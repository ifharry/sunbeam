exports.done = false;
const b = require('./cjs-circ-b.cjs');
exports.bDoneWhenLoaded = b.done;
exports.done = true;
