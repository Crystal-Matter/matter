require "log"

module Matter
  module Commissioning
    # FailsafeTimer manages dual timers for commissioning safety
    #
    # The failsafe mechanism uses two timers:
    # 1. Primary timer: Can be re-armed/extended on subsequent ArmFailSafe calls
    # 2. Cumulative timer: Started once, never extended, provides hard limit
    #
    # Either timer expiring triggers the expiry callback, which performs rollback.
    #
    # Matter Core Spec §11.10.7.2 - ArmFailSafe Command & Fail Safe Context
    class FailsafeTimer
      Log = ::Log.for("matter.commissioning.failsafe_timer")

      property associated_fabric_index : UInt8?

      @completed : Bool
      @primary_channel : Channel(Nil)
      @cumulative_channel : Channel(Nil)
      @expiry_callback : Proc(Nil)
      @primary_expiry : Time::Instant
      @cumulative_expiry : Time::Instant

      # Create a new failsafe timer with dual timer architecture
      #
      # @param fabric_index Fabric index associated with this failsafe context (or nil for PASE)
      # @param expiry_length Primary timer duration in seconds
      # @param max_cumulative Maximum cumulative duration in seconds
      # @param expiry_callback Callback invoked when either timer expires
      def initialize(
        fabric_index : UInt8?,
        expiry_length : UInt16,
        max_cumulative : UInt16,
        @expiry_callback : Proc(Nil),
      )
        @associated_fabric_index = fabric_index
        @completed = false
        now = Time.instant
        @primary_expiry = now + expiry_length.seconds
        @cumulative_expiry = now + max_cumulative.seconds

        # Start both timers
        @primary_channel = Channel(Nil).new
        @cumulative_channel = Channel(Nil).new
        start_timer(@primary_channel, @primary_expiry, "Primary")
        start_timer(@cumulative_channel, @cumulative_expiry, "Cumulative")

        Log.info { "Failsafe armed: primary=#{expiry_length}s, cumulative=#{max_cumulative}s, fabric=#{fabric_index || "PASE"}" }
      end

      # Re-arm the primary timer with a new expiry duration
      #
      # The cumulative timer is NOT extended - it continues counting from the original start.
      # This prevents unbounded commissioning by repeated re-arming.
      #
      # @param fabric_index Must match the associated fabric (or both nil)
      # @param expiry_length New primary timer duration (0 = immediate expiration)
      def re_arm(fabric_index : UInt8?, expiry_length : UInt16) : Nil
        # Validation: can't re-arm if already expired/completed
        if @completed
          raise ArgumentError.new("Cannot re-arm completed failsafe")
        end

        # Validation: fabric must match
        if @associated_fabric_index != fabric_index
          raise ArgumentError.new("Fabric mismatch: expected #{@associated_fabric_index}, got #{fabric_index}")
        end

        # Handle immediate expiration (expiry_length = 0)
        if expiry_length == 0
          Log.info { "Failsafe immediate expiration requested" }
          expire
          return
        end

        @primary_channel.close
        @primary_expiry = Time.instant + expiry_length.seconds
        @primary_channel = Channel(Nil).new
        start_timer(@primary_channel, @primary_expiry, "Primary")

        Log.info { "Failsafe re-armed: primary=#{expiry_length}s, cumulative continues" }
      end

      # Mark the failsafe as completed successfully
      #
      # Stops both timers and prevents expiration callback from firing.
      # Called when CommissioningComplete succeeds.
      def complete : Nil
        return if @completed

        @completed = true

        # Closing also works when the expiring fiber has stopped receiving.
        @primary_channel.close
        @cumulative_channel.close

        Log.info { "Failsafe completed successfully" }
      end

      # Trigger failsafe expiration and invoke rollback callback
      #
      # Called automatically when either timer expires, or manually via re_arm(0).
      def expire : Nil
        return if @completed

        complete

        Log.warn { "Failsafe expired - triggering rollback" }

        # Invoke expiry callback in a new fiber to avoid scheduling issues
        # This ensures the callback can properly interact with other fibers (like tests)
        spawn do
          @expiry_callback.call
        rescue ex
          Log.error(exception: ex) { "Error in failsafe expiry callback (primary_expiry=#{@primary_expiry} cumulative_expiry=#{@cumulative_expiry})" }
        end

        # Yield to let the callback fiber run
        Fiber.yield
      end

      # Check if failsafe is still running (not completed or expired)
      def running? : Bool
        !@completed
      end

      # Get time remaining on primary timer (nil if expired)
      def primary_time_remaining : Time::Span?
        return if @completed

        remaining = @primary_expiry - Time.instant
        remaining > Time::Span.zero ? remaining : nil
      end

      # Get time remaining on cumulative timer (nil if expired)
      def cumulative_time_remaining : Time::Span?
        return if @completed

        remaining = @cumulative_expiry - Time.instant
        remaining > Time::Span.zero ? remaining : nil
      end

      private def start_timer(channel : Channel(Nil), deadline : Time::Instant, name : String) : Nil
        spawn(name: "Failsafe #{name} Timer") do
          remaining = deadline - Time.instant
          if remaining > Time::Span.zero
            select
            when channel.receive?
              # Cancelled by completion or re-arm.
            when timeout(remaining)
            end
          end
          # A re-arm may have retired this timer while its timeout was ready.
          unless @completed || channel.closed?
            Log.warn { "#{name} failsafe timer expired" }
            expire
          end
        end
      end

      def close : Nil
        complete
      end
    end
  end
end
