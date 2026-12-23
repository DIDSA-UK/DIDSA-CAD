// Parts of Kiri:Moto that are not in the app: its screens, its other machines (CNC, laser, resin) and its file readers.
const none = { init() {} };
const missing = class {
    constructor() {
        throw new Error('not in this build');
    }
};

export {
    none as CAM, none as DRAG, none as LASER, none as SLA, none as WEDM, none as WJET,
    none as load, none as render, none as util, none as api, none as ajax, none as local,
    missing as JSZip, missing as RasterPath, missing as Slicer, missing as Probe, missing as Trace, missing as Topo, missing as tool, missing as PNG,
};
export function raster_slice() {}
export function rotatePoints() {}
export default none;
