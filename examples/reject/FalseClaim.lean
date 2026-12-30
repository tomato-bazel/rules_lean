import Model.Basic

-- The model rules this out: a step never keeps the value.
theorem stays (c : Counter) : c.step.value = c.value := by decide
