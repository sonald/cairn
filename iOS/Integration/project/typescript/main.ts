import {twice} from "./math";
export function caller() { return ["石", twice(21)]; }
import {calculator} from "./math";
export const answer = calculator.apply(21);
