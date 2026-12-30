# SPDX-License-Identifier: EPL-2.0
# Host-side pure policy. Input state, proof and ref observation must come from
# the protected host, never directly from a worker or its turn's stdout.
def shape($ks): type=="object" and keys==($ks|sort);
def ident: type=="string" and test("\\A[a-z0-9][a-z0-9._:-]{0,127}\\z");
def hex40: type=="string" and test("\\A[a-f0-9]{40}\\z") and .!="0000000000000000000000000000000000000000";
def hex64: type=="string" and test("\\A[a-f0-9]{64}\\z");
def positive: type=="number" and .==floor and .>=1 and .<=2147483647;
def head_ref:
  type=="string" and length<=255 and startswith("refs/heads/")
  and (contains("..")|not) and (endswith(".")|not)
  and (split("/")|all(.[]; test("\\A[a-zA-Z0-9_-][a-zA-Z0-9._-]*\\z") and (endswith(".lock")|not)));
def turn_uuid: type=="string" and test("\\A[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\\z");
def distinct_values: length==(unique|length);
def outcome_contract:
  shape(["outcomeRev","acceptanceIds","generation","expectedRef","expectedHead"])
  and (.outcomeRev|positive) and (.generation|positive)
  and (.expectedRef|head_ref) and (.expectedHead|hex40)
  and (.acceptanceIds | type=="array" and length>=1 and length<=128
      and all(.[]; shape(["id","proofKinds"]) and (.id|ident)
          and (.proofKinds | type=="array" and length>=1 and length<=16
              and all(.[]; ident) and distinct_values))
      and (map(.id)|distinct_values));
def proof_row:
  shape(["outcomeRev","generation","expectedRef","expectedHead","acceptanceId","proofKind","receiptId"])
  and (.outcomeRev|positive) and (.generation|positive) and (.expectedRef|head_ref) and (.expectedHead|hex40)
  and (.acceptanceId|ident) and (.proofKind|ident) and (.receiptId|ident);
def required_kind($contract; $proof):
  any($contract.acceptanceIds[]; .id==$proof.acceptanceId and (.proofKinds|index($proof.proofKind)!=null));
def contract_pin($contract; $proof):
  $proof.outcomeRev==$contract.outcomeRev and $proof.expectedRef==$contract.expectedRef
  and $proof.expectedHead==$contract.expectedHead;
def outcome_state:
  shape(["questId","contract","accepted"]) and (.questId|ident) and (.contract|outcome_contract)
  and (.contract as $c | .accepted | type=="array" and length<=($c.acceptanceIds|length)
       and all(.[]; . as $a | proof_row and contract_pin($c; $a) and .generation<=$c.generation
           and required_kind($c; $a))
       and (map(.acceptanceId)|distinct_values) and (map(.receiptId)|distinct_values));
def admitted_turn:
  shape(["workerId","runId","turnId","revision","snapshotSha256","questId","generation","outcomeRev","expectedRef","expectedHead"])
  and (.workerId|ident) and (.runId|ident) and (.turnId|turn_uuid) and (.revision|hex40)
  and (.snapshotSha256|hex64) and (.questId|ident) and (.generation|positive)
  and (.outcomeRev|positive) and (.expectedRef|head_ref) and (.expectedHead|hex40);
def trusted_ref_observation:
  shape(["ref","head"]) and (.ref|head_ref) and (.head|hex40);
def same_ref($s; $o):
  $s.contract.expectedRef==$o.ref and $s.contract.expectedHead==$o.head;
def result($status; $state):
  {result:$status,state:$state,
   pending:([$state.contract.acceptanceIds[].id] - [$state.accepted[].acceptanceId])}
  | .parentStatus = (if (.pending|length)==0 then "complete" else "partial" end);
def quarantine($state; $observed):
  result("quarantined_unexpected_head"; $state) + {parentStatus:"quarantined",observed:$observed};
# Before a successor can be admitted, the host supplies its persisted expected
# ref/head and the fresh read. A mismatch never rewrites the contract.
def reconcile_outcome:
  if (shape(["state","observed"]) and (.state|outcome_state) and (.observed|trusted_ref_observation)|not)
  then error("invalid outcome state or authoritative ref observation")
  elif same_ref(.state; .observed) then result("matched"; .state)
  else quarantine(.state; .observed)
  end;
# The host first binds the caller to its real admitted turn, and independently
# verifies the receipt and ref. It applies result.state as one CAS transaction.
def record_outcome:
  if (shape(["state","observed","admission","evidence"])
      and (.state|outcome_state) and (.observed|trusted_ref_observation)
      and (.admission|admitted_turn)
      and (.evidence|shape(["admission","proof"]) and (.admission|admitted_turn) and (.proof|proof_row))|not)
  then error("invalid protected outcome input")
  else .state as $s | .observed as $o | .admission as $t | .evidence.proof as $p
    | if (same_ref($s; $o)|not) then quarantine($s; $o)
      elif .evidence.admission!=$t or $t.questId!=$s.questId or (contract_pin($s.contract; $t)|not)
        or $t.generation!=$s.contract.generation or $p.generation!=$s.contract.generation
      then result("rejected_stale_admission"; $s)
      elif (contract_pin($s.contract; $p)|not) then result("rejected_wrong_pin"; $s)
      elif (required_kind($s.contract; $p)|not) then result("rejected_wrong_criterion_or_kind"; $s)
      elif ($s.accepted|index($p))!=null then result("already_recorded"; $s)
      elif any($s.accepted[]; .acceptanceId==$p.acceptanceId or .receiptId==$p.receiptId)
      then result("rejected_conflicting_receipt"; $s)
      else result("recorded"; ($s | .accepted+=[$p]))
      end
  end;
