package db

import "context"

// The per-task outcome card is the baseline layer for RSI comparisons. It
// consolidates what a task produced and what it cost so a later harness or
// lesson change can be judged against a number instead of an impression.
// Metric selection follows harness2 (Google Research, Apache-2.0,
// arXiv 2610.14224) and the task-gain / retained-gain / improver-gain taxonomy
// used by the awesome-rsi list (lobehub).

// TaskOutcomeFindings is the finding disposition and severity split.
type TaskOutcomeFindings struct {
	Total         int `json:"total"`
	Confirmed     int `json:"confirmed"` // confirmed, resolved, or fixed
	Open          int `json:"open"`      // pending or in_progress
	FalsePositive int `json:"false_positive"`
	Duplicate     int `json:"duplicate"`
	Critical      int `json:"critical"` // confirmed only
	High          int `json:"high"`
	Medium        int `json:"medium"`
	Low           int `json:"low"`
}

// TaskOutcomeRetests is the retest verdict split for this task's findings.
type TaskOutcomeRetests struct {
	Reproduced   int `json:"reproduced"`
	Fixed        int `json:"fixed"`
	Inconclusive int `json:"inconclusive"`
}

// TaskOutcomeTokens is the task's result-row token total.
type TaskOutcomeTokens struct {
	InputTokens      int `json:"input_tokens"`
	OutputTokens     int `json:"output_tokens"`
	CacheReadTokens  int `json:"cache_read_tokens"`
	CacheWriteTokens int `json:"cache_write_tokens"`
}

// TaskOutcome is one task's production and cost baseline.
type TaskOutcome struct {
	TaskID      int64               `json:"task_id"`
	Status      string              `json:"status"`
	CategoryID  int64               `json:"category_id"`
	CompanyID   int64               `json:"company_id"`
	Findings    TaskOutcomeFindings `json:"findings"`
	Retests     TaskOutcomeRetests  `json:"retests"`
	Tokens      TaskOutcomeTokens   `json:"tokens"`
	ToolCalls   int                 `json:"tool_calls"`
	SkillMisses int                 `json:"skill_misses"`
	WallSeconds int64               `json:"wall_seconds"`
}

// TaskOutcome returns the outcome card for one live task. sql.ErrNoRows means
// the task does not exist or is deleted.
func (d *DB) TaskOutcome(ctx context.Context, taskID int64) (TaskOutcome, error) {
	var o TaskOutcome
	err := d.QueryRowContext(ctx, `
		SELECT t.id, t.status,
		       COALESCE(t.category_id,0), COALESCE(t.company_id,0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('confirmed','resolved','fixed')),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('pending','in_progress')),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status='false_positive'),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status='duplicate'),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('confirmed','resolved','fixed') AND severity='critical'),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('confirmed','resolved','fixed') AND severity='high'),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('confirmed','resolved','fixed') AND severity='medium'),0),
		       COALESCE((SELECT COUNT(*) FROM findings WHERE task_id=t.id AND status IN ('confirmed','resolved','fixed') AND severity='low'),0),
		       COALESCE((SELECT COUNT(*) FROM finding_retests fr JOIN findings f2 ON f2.id=fr.finding_id WHERE f2.task_id=t.id AND fr.verdict='reproduced'),0),
		       COALESCE((SELECT COUNT(*) FROM finding_retests fr JOIN findings f2 ON f2.id=fr.finding_id WHERE f2.task_id=t.id AND fr.verdict='fixed'),0),
		       COALESCE((SELECT COUNT(*) FROM finding_retests fr JOIN findings f2 ON f2.id=fr.finding_id WHERE f2.task_id=t.id AND fr.verdict='inconclusive'),0),
		       COALESCE((SELECT SUM(input_tokens) FROM activity WHERE exploration_id=t.exploration_id AND kind='result'),0),
		       COALESCE((SELECT SUM(output_tokens) FROM activity WHERE exploration_id=t.exploration_id AND kind='result'),0),
		       COALESCE((SELECT SUM(cache_read_tokens) FROM activity WHERE exploration_id=t.exploration_id AND kind='result'),0),
		       COALESCE((SELECT SUM(cache_write_tokens) FROM activity WHERE exploration_id=t.exploration_id AND kind='result'),0),
		       COALESCE((SELECT COUNT(*) FROM tool_usage WHERE task_id=t.id),0),
		       COALESCE((SELECT COUNT(*) FROM skill_usage WHERE task_id=t.id AND NOT found),0),
		       GREATEST(0, CAST(unixepoch(COALESCE(t.completed_at, now())) - unixepoch(COALESCE(t.first_run_at, t.created_at)) AS INTEGER))
		FROM tasks t
		WHERE t.id=$1 AND t.deleted_at IS NULL`, taskID).Scan(
		&o.TaskID, &o.Status,
		&o.CategoryID, &o.CompanyID,
		&o.Findings.Total, &o.Findings.Confirmed, &o.Findings.Open,
		&o.Findings.FalsePositive, &o.Findings.Duplicate,
		&o.Findings.Critical, &o.Findings.High, &o.Findings.Medium, &o.Findings.Low,
		&o.Retests.Reproduced, &o.Retests.Fixed, &o.Retests.Inconclusive,
		&o.Tokens.InputTokens, &o.Tokens.OutputTokens,
		&o.Tokens.CacheReadTokens, &o.Tokens.CacheWriteTokens,
		&o.ToolCalls, &o.SkillMisses, &o.WallSeconds,
	)
	return o, err
}
