pub fn run(x: i64) i64 {
    var sum: i64 = 0;
    var i: i64 = 1;
    while (i <= x) : (i += 1) sum += i;
    return sum;
}
