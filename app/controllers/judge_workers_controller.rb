class JudgeWorkersController < ApplicationController
  before_action :admin_authorization
  before_action :set_worker, except: :create
  before_action :refuse_revoked, only: %i[update rotate revoke pause resume]

  def create
    worker = JudgeWorker.new(name: params[:name].to_s.strip)
    unless worker.valid?
      @toast = { title: 'Judge worker', type: :warning, body: worker.errors.full_messages.to_sentence }
      return respond_toast
    end
    JudgeWorker.transaction do
      AuditLog.paused do
        worker, @token = JudgeWorker.issue!(name: worker.name, created_by: current_user)
      end
      AuditLog.record!(auditable: worker, action: 'create_worker', object_changes: { 'name' => [nil, worker.name] })
    end
    @worker = worker
    @judge_card = JudgePool::Health.card
    render 'token'
  rescue ActiveRecord::RecordNotUnique
    @toast = { title: 'Judge worker', type: :warning, body: 'Name has already been taken' }
    respond_toast
  end

  def update
    attrs = params.require(:judge_worker).permit(:max_concurrency, :max_runners_per_job, :allowed_kinds)
    if @worker.update(attrs)
      @toast = { title: 'Judge worker', body: "#{@worker.name} updated." }
    else
      @toast = { title: 'Judge worker', type: :warning, body: @worker.errors.full_messages.to_sentence }
    end
    respond_toast
  end

  def rotate
    JudgeWorker.transaction do
      AuditLog.paused { @token = @worker.rotate_token! }
      AuditLog.record!(auditable: @worker, action: 'rotate_token')
    end
    @judge_card = JudgePool::Health.card
    render 'token'
  end

  def revoke
    JudgeWorker.transaction do
      AuditLog.paused { @worker.revoke! }
      AuditLog.record!(auditable: @worker, action: 'revoke_token', object_changes: { 'revoked_at' => [nil, @worker.revoked_at] })
    end
    @toast = { title: 'Judge worker', body: "#{@worker.name} revoked." }
    respond_toast
  end

  # A worker already paused by hand is left alone: its reason and the audit row
  # that names who paused it stay those of the first pause.
  def pause
    if @worker.paused
      @toast = { title: 'Judge worker', type: :warning, body: "#{@worker.name} is already paused." }
      return respond_toast
    end
    @worker.update(paused: true, pause_reason: params[:reason].to_s.strip.presence)
    @toast = { title: 'Judge worker', body: "#{@worker.name} paused." }
    respond_toast
  end

  def resume
    @worker.update(paused: false, pause_reason: nil)
    @toast = { title: 'Judge worker', body: "#{@worker.name} resumed." }
    respond_toast
  end

  private

  def set_worker
    @worker = JudgeWorker.find(params[:id])
  end

  def refuse_revoked
    return unless @worker.revoked?
    @toast = { title: 'Judge worker', type: :warning, body: "#{@worker.name} is revoked." }
    respond_toast
  end

  # The toast, and the workers card drawn again so it shows the new state.
  def respond_toast
    respond_to do |format|
      format.turbo_stream do
        @judge_card = JudgePool::Health.card
        render 'toast_and_card'
      end
      format.html { redirect_to grader_processes_path, flash: { notice: @toast[:body] } }
    end
  end
end
