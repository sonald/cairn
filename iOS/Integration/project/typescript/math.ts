export function twice(n: number): number { return n + n; }

export interface Calculator { apply(n: number): number; }
export class Doubler implements Calculator {
    apply(n: number) { return twice(n); }
}
export const calculator: Calculator = new Doubler();
