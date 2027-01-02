// Public toolchain canary only; does not execute any assistive product.
#[test]
fn standard_runner_native_canary() {
    assert_eq!((1u64..=100).sum::<u64>(), 5050);
}
