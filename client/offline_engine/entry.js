// The offline engine as one file that runs in two parts: the worker that slices, and the helpers it starts for the heavy steps.
// Which one a copy is depends on a line the page puts in front of it (page.html), so the code is loaded once and not twice.
if (self.didsaHelper) {
    require('kiri/kiri/run/minion.js');
    // Kiri's helpers keep their errors to themselves, and the worker then waits for ever. Thrown outside its own `try`, one reaches the
    // worker, which ends the job (worker.js).
    const tell = error => setTimeout(() => {
        throw error;
    });
    for (const [name, work] of Object.entries(self.minion)) {
        if (typeof work !== 'function') continue;
        self.minion[name] = (...data) => {
            try {
                return work(...data);
            } catch (error) {
                tell(error);
            }
        };
    }
    self.addEventListener('unhandledrejection', event => tell(event.reason));
} else {
    require('./worker.js');
}
