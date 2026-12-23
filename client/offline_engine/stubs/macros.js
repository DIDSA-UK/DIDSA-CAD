// Stands in for the engine's script runner. All that is ever asked of it is one number by its name, as in "M106 S{fan_speed}",
// so that is all it can do: no text is run as a program.
export async function createVM() {
    let values = {};
    return {
        setContext(context) {
            values = context;
            return this;
        },
        eval(name) {
            const value = values[name.trim()];
            return typeof value === 'number' ? value : 0;
        },
        dispose() {},
    };
}
