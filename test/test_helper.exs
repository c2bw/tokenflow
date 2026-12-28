# A busy machine can take longer than the 100 ms that ExUnit waits by default.
ExUnit.start(assert_receive_timeout: 2_000)
