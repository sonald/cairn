package main
func twice(n int) int { return n + n }

type Calculator interface { Apply(int) int }
type Doubler struct{}
func (Doubler) Apply(n int) int { return twice(n) }
var calculator Calculator = Doubler{}
func answer() int { return calculator.Apply(21) }
