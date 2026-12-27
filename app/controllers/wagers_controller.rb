class WagersController < ApplicationController
  # Scoring settles money, so it belongs to the book alone. The view has always
  # hidden these controls from players; that hid the buttons, not the routes.
  before_action :require_admin!, only: [:mark_as_win, :mark_as_loss, :mark_as_push]
  before_action :load_reachable_wager, only: [:destroy, :move]
  before_action :load_slip_account, only: [:confirm_pending, :cancel_pending]

  def bet_slip
    @bet_slips = wagers([:pending, :confirmed]).
      group_by { |wager| [wager.status, wager.account] }.
      map { |(status, account), wagers|
        BetSlipViewModel.new(status, account, wagers, current_user)
      }.sort_by(&method(:bet_slip_sort_order))
  end

  def history
    @wagers_by_account = wagers([:win, :loss, :push, :confirmed]).group_by(&:account)
    # nil for everybody but the book - see HouseLedger.
    @house_ledger = HouseLedger.for(current_user)
  end

  def create
    respond_to do |format|
      @line_id = wager_params[:line_id]
      sanitize_params

      format.js { create_wager if valid_account_id? }
    end
  end

  def destroy
    if @wager.pending?
      @wager.destroy
      @notice = "Wager #{@wager.id} has been cancelled."
    elsif @wager.canceled?
      # Expired while the page was open.
      @error = "That wager has already been cancelled.".html_safe
    else
      @error = "Confirmed wagers cannot be cancelled.".html_safe
    end
  end

  # Puts a pending wager on another of the same player's accounts: the fix
  # for a bet added under the wrong one, without deleting it and finding the
  # line again - which may have moved, or closed, in the meantime.
  #
  # Pending only. A confirmed wager is money the book has accepted against
  # one account's credit, and moving that is a correction for the book to
  # make, not a button.
  #
  # The target is looked up among the wager owner's accounts rather than the
  # signed-in user's, so the book can move a player's bet between that
  # player's accounts and nobody can move one across to somebody else.
  #
  # Credit is not checked here. It never is while a wager is pending - the
  # check belongs to confirmation, and the wager still has to pass it there
  # against the account it lands on.
  #
  # The check and the write happen under a row lock, on the row as it is
  # then. The wager was read before this action began, and Confirm in another
  # tab can commit in between; deciding on that earlier copy moved a wager
  # the book had just accepted. with_lock reloads before it yields.
  def move
    target = @wager.account.user.accounts.find_by(id: params[:account_id])

    outcome = @wager.with_lock do
      if !@wager.pending?
        :not_pending
      elsif target.nil? || target.id == @wager.account_id
        :not_there
      else
        @wager.update!(account: target, bet_slip: BetSlip.pending.find_or_create_by!(account_id: target.id))
        :moved
      end
    end

    case outcome
    when :moved
      redirect_to bet_slip_wagers_path, notice: "Moved to #{target.display_name}'s slip."
    when :not_pending
      redirect_to bet_slip_wagers_path, alert: "Only a pending wager can be moved."
    else
      redirect_to bet_slip_wagers_path, alert: "That wager cannot be moved there."
    end
  rescue ActiveRecord::RecordNotFound
    # Cancelled in another tab between the read and the lock.
    redirect_to bet_slip_wagers_path, alert: "That wager is no longer on your slip."
  end

  def confirm_pending
    @wagers = pending_wagers_on_slip
    if @wagers.size.zero?
      redirect_to bet_slip_wagers_path, error: "No pending wagers to confirm."
    else
      confirmed = 0
      errors = []
      @wagers.each do |wager|
        begin
          # Under a row lock, on the row as it is now. This list was read a
          # moment ago, and a wager on it may since have been moved to the
          # player's other account or cancelled from another tab. Confirming
          # the earlier copy would accept it on the account it moved to,
          # having checked credit against the one it left.
          wager.with_lock do
            next unless wager.pending? && wager.account_id == @account.id

            wager.confirmed!
            confirmed += 1
          end
        rescue ActiveRecord::RecordNotFound
          next
        rescue ActiveRecord::RecordInvalid => e
          errors << "#{wager}: #{e.message.sub('Validation failed:', '')}"
        end
      end
      # Counted as they go through, now that a wager can be passed over
      # without being an error.
      redirect_to bet_slip_wagers_path, notice: (["#{confirmed} wagers confirmed."] + errors).join("<br>").html_safe
    end
  end

  def cancel_pending
    @wagers = pending_wagers_on_slip
    if @wagers.size.zero?
      redirect_to bet_slip_wagers_path, error: "No pending wagers to cancel."
    else
      # Counted from what destroy_all returns. It resets the relation it was
      # called on, so @wagers.size afterwards re-counts and finds none.
      cancelled = @wagers.destroy_all.size
      redirect_to bet_slip_wagers_path, notice: "#{cancelled} wagers cancelled"
    end
  end

  def mark_as_win
    @wager = Wager.find(params[:id])
    if @wager.confirmed?
      @wager.win!
      redirect_to bet_slip_wagers_path, notice: "Wager #{@wager.id} has been scored a win."
    else
      redirect_to bet_slip_wagers_path, error: "Wager #{@wager.id} cannot be scored as it is not confirmed."
    end
  end

  def mark_as_loss
    @wager = Wager.find(params[:id])
    if @wager.confirmed?
      @wager.loss!
      redirect_to bet_slip_wagers_path, notice: "Wager #{@wager.id} has been scored a loss."
    else
      redirect_to bet_slip_wagers_path, error: "Wager #{@wager.id} cannot be scored as it is not confirmed."
    end
  end

  def mark_as_push
    @wager = Wager.find(params[:id])
    if @wager.confirmed?
      @wager.push!
      redirect_to bet_slip_wagers_path, notice: "Wager #{@wager.id} has been scored a push."
    else
      redirect_to bet_slip_wagers_path, error: "Wager #{@wager.id} cannot be scored as it is not confirmed."
    end
  end

  private

  # Wager.find would happily hand over anybody's wager to anybody who could
  # name its id.
  def load_reachable_wager
    @wager = Wager.find_by(id: params[:id])

    deny!("That wager is not yours.") unless @wager && reachable_account?(@wager.account_id)
  end

  # Which slip the button was pressed on. Confirm and Cancel all are rendered
  # once per account, on that account's slip, counting that slip's wagers -
  # and both used to take current_user.wagers.pending, every account at once.
  #
  # Keyed on the account rather than routed through BetSlipsController,
  # which does take one slip: the page groups by account, not by BetSlip row,
  # and nothing here has ever closed a BetSlip, so the rows are not what the
  # player is looking at.
  #
  # No account is a refusal, not "all of them". A page left open across the
  # deploy posts the old link, and all of them is the behaviour being removed.
  def load_slip_account
    if params[:account_id].blank?
      return redirect_to bet_slip_wagers_path, alert: "Choose which slip, then try that again."
    end

    @account = Account.find_by(id: params[:account_id])

    deny!("That bet slip is not yours.") unless @account && reachable_account?(@account.id)
  end

  # On wagers.account_id, the same column the bet slips page groups by.
  def pending_wagers_on_slip
    Wager.pending.where(account_id: @account.id)
  end

  def wagers(statuses)
    scope = Wager.
      where(status: statuses).
      includes(:line, :contestant, account: [user: :accounts]).
      order(placed_at: :desc)
    unless current_user.admin?
      scope = scope.joins(:account).where(accounts: { user_id: current_user.id })
    end
    scope
  end

  def valid_account_id?
    # A player with several accounts gets a button per account and nothing
    # chosen in advance, so a bet can arrive naming none. Guessing one is the
    # mistake those buttons replace.
    if wager_params[:account_id].blank?
      @error = "Choose which account this bet is for."
      return false
    end

    if current_user.account_ids.exclude?(wager_params[:account_id].to_i)
      @error = "Nice try - you do not have access to that account.".html_safe
      return false
    end

    true
  end

  def create_wager
    wager = slip.wagers.build(wager_params)
    if wager.save
      @wager = wager
      @notice = "Added to your bet slip. You now have #{current_user.wagers.pending.count} pending wager(s).".html_safe
    else
      @error = "There was a problem creating your wager. #{wager.errors.full_messages.join('. ')}".html_safe
    end
  end

  def wager_params
    params.require(:wager).permit(:line_id, :account_id, :amount)
  end

  def slip
    @slip ||= BetSlip.pending.find_or_create_by!(account_id: wager_params[:account_id])
  end

  def sanitize_params
    params[:wager][:amount] = params[:wager][:amount].gsub(/[\$\,]/, "")
  end

  # Pending first, then the order the accounts were opened in - the same
  # order the bet sheet lays its account buttons out in, so one account is
  # always the upper slip and the left-hand button.
  def bet_slip_sort_order(bet_slip)
    [
      bet_slip.status == "pending" ? 0 : 1,
      bet_slip.account.id
    ]
  end
end
