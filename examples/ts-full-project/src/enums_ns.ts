export enum Direction {
  Up = 1,
  Down,
  Left,
  Right,
}

export enum LogLevel {
  Debug = "DEBUG",
  Info = "INFO",
  Error = "ERROR",
}

export const enum BitMask {
  None = 0,
  Read = 1,
  Write = 2,
  Exec = 4,
}

export namespace Geometry {
  export const PI_APPROX = 3.14159;

  export function areaCircle(r: number): number {
    return PI_APPROX * r * r;
  }
}

export namespace Geometry {
  export function perimeterRect(w: number, h: number): number {
    return 2 * (w + h);
  }
}
