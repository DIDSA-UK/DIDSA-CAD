// The offline engine as one file that runs in two parts: the worker that slices, and the helpers it starts for the heavy steps.
// Which one a copy is depends on a line the page puts in front of it (page.html), so the code is loaded once and not twice.
if (self.didsaHelper) {
    require('kiri/kiri/run/minion.js');
} else {
    require('./worker.js');
}
