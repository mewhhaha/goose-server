import server.metrics;

fn main() {
    var values: i64[100] = [0; 100];
    var scratch: i64[100] = [0; 100];
    var empty = metrics::track(values[..0]);
    assert(!metrics::record(empty, 0));
    assert(metrics::summary(empty, scratch[..]).size == 0);
    var costs = metrics::track(values[..]);
    assert(!metrics::record(costs, -1));
    assert(metrics::record(costs, 800, 400));
    for i in 100 {
        assert(metrics::record(costs, 100 - i, 90));
    }
    assert(costs.count == 101 && costs.over == 11 && costs.maximum == 800);
    assert(metrics::summary(costs, scratch[..99]).size == 0);
    let s = metrics::summary(costs, scratch[..]);
    assert(s.size == 100 && s.p50 == 50 && s.p95 == 95 && s.p99 == 99);
    assert(values[1] == 100 && costs.next == 1);
    assert(metrics::record(costs, 0));
    assert(metrics::summary(costs, scratch[..]).p99 == 98);
    var stamps: metrics::Stamp[3] = [metrics::Stamp {}; 3];
    var flight = metrics::feedback(stamps[..]);
    var samples = metrics::track(values[..]);
    assert(metrics::sent(flight, 0xfffffffe, 5));
    assert(!metrics::sent(flight, 0xfffffffe, 6));
    assert(metrics::sent(flight, 0xffffffff, 10));
    assert(!metrics::sent(flight, 0, 9));
    assert(metrics::sent(flight, 0, 20));
    assert(metrics::sent(flight, 2, 30) && flight.evicted == 1);
    assert(metrics::confirmed(flight, 1, 50, samples) == 0);
    assert(metrics::confirmed(flight, 0, 19, samples) == 0);
    assert(metrics::confirmed(flight, 0, 50, samples) == 2);
    assert(samples.count == 2 && values[0] == 40 && values[1] == 30);
    assert(metrics::confirmed(flight, 0, 70, samples) == 0 && flight.len == 1);
    metrics::reset(flight);
    assert(flight.len == 0 && metrics::confirmed(flight, 2, 70, samples) == 0);
    print("metrics tests passed");
}
