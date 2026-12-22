# A slow CI machine can take longer than the default 100 ms to deliver a
# message that is on its way. Waiting longer costs nothing when it arrives.
ExUnit.start(assert_receive_timeout: 1_000)
