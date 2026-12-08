exports.done = false;
const a = require('./cjs-circ-a.cjs');
exports.aDoneWhenLoaded = a.done;
exports.done = true;
