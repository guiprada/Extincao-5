// ann.js — a JS port of the forward pass in qpd/ann_neat.lua.
//
// qpd/ann_neat.lua is the REFERENCE. This file must reproduce it exactly, not
// merely approximately: test.html replays golden vectors produced by the Lua
// and compares within 1e-12. Where a choice here looks arbitrary, it is
// matching Lua, and the comment says so.
//
// Only the forward pass is ported. Mutation, crossover and speciation stay in
// Lua -- the browser replays a trained genome, it does not evolve one.

// ============================================================
// activation functions
// ============================================================
// Ported from qpd/ann_activation_functions.lua, signature (a, response, params).
//
// NOTE tanh is computed from exponentials, NOT Math.tanh. The Lua spells it
// (e^a - e^-a) / (e^a + e^-a), and a library tanh is correctly rounded where
// that expression is not, so the two differ in the last bits. Matching the
// reference beats being more accurate than it.
export const activationFunctions = {
  identity: (a) => a,

  binary_step: (a, response) => (a >= response ? 1 : 0),

  // Lua: sigmoid(a, _bias, parameters) -- the activation RESPONSE IS IGNORED
  // and the divisor comes from parameters.sigmoid. A missing parameter is an
  // arithmetic error on nil in Lua, so it throws here rather than yield NaN.
  sigmoid: (a, _response, params) => {
    const p = params && params.sigmoid;
    if (typeof p !== "number") {
      throw new Error("sigmoid: parameters.sigmoid is required, got " + JSON.stringify(params));
    }
    return 1 / (1 + Math.exp(-a / p));
  },

  tanh: (a) => (Math.exp(a) - Math.exp(-a)) / (Math.exp(a) + Math.exp(-a)),

  tanh_lua: (a) => Math.tanh(a),

  relu: (a) => (a <= 0 ? 0 : a),

  softplus: (a) => Math.log(1 + Math.exp(a)),

  silu: (a) => a / (1 + Math.exp(-a)),
};

// ============================================================
// network construction
// ============================================================

class Neuron {
  constructor(gene) {
    this.id = gene.id;
    this.type = gene.neuron_type;
    this.x = gene.x;
    this.y = gene.y;
    this.activationResponse = gene.activation_response;
    this.activationParameters = gene.activation_function_parameters;

    const fn = activationFunctions[gene.activation_function_name];
    if (!fn) {
      throw new Error(`unknown activation function "${gene.activation_function_name}" on neuron ${gene.id}`);
    }
    this.activationFunctionName = gene.activation_function_name;
    this.activationFunction = fn;

    // Persist across getOutputs() calls: a recurrent link reads the value a
    // neuron held on the PREVIOUS tick, so this is the network's state.
    this.activationSum = 0;
    this.activationOutput = 0;

    this.inputLinks = [];
    this.outputLinks = [];
  }

  activate() {
    this.activationOutput = this.activationFunction(
      this.activationSum, this.activationResponse, this.activationParameters);
  }

  update(input) {
    // ⛔ Lua writes `if input then`, and in Lua 0 is TRUTHY -- only nil and
    // false are falsy. In JS 0 is falsy, so `if (input)` would send every
    // zero-valued input down the summation branch instead of setting it
    // directly.
    //
    // ⚠️ MEASURED: the golden vectors do NOT catch this. An input neuron has
    // no incoming links, so the buggy branch sums to 0 and fn(0) == fn(0) --
    // identical output. Both fixtures were mutated to the JS-truthiness bug
    // and both still passed. The guard is kept because it is what the Lua
    // does and it WOULD matter the moment an input neuron gains an incoming
    // link; it is simply not covered. A synthetic fixture with exactly that
    // shape is what would cover it.
    if (input !== undefined && input !== null) {
      this.activationSum = input;
    } else {
      let sum = 0;
      // Summation order is the order links were attached, which is
      // genome.links order filtered to enabled. Float addition is not
      // associative, so this order is part of the contract.
      for (let i = 0; i < this.inputLinks.length; i++) {
        const link = this.inputLinks[i];
        sum += link.weight * link.inputNeuron.activationOutput;
      }
      this.activationSum = sum;
    }
    this.activate();
  }
}

class Network {
  constructor(layers, neuronsById) {
    this.layers = layers;
    this.neuronsById = neuronsById;
  }

  getOutputs(inputs) {
    const first = this.layers[0];
    // Lua iterates ipairs(layers[1]) and reads inputs[index]; a short inputs
    // array leaves later neurons taking the summation branch. Refuse instead:
    // silently evaluating a differently-shaped network is the failure this
    // whole exercise exists to prevent.
    if (!Array.isArray(inputs) || inputs.length !== first.length) {
      throw new Error(`getOutputs: expected ${first.length} inputs, got ${Array.isArray(inputs) ? inputs.length : typeof inputs}`);
    }

    for (let i = 0; i < first.length; i++) {
      first[i].update(inputs[i]);
    }
    for (let l = 1; l < this.layers.length; l++) {
      const layer = this.layers[l];
      for (let j = 0; j < layer.length; j++) {
        layer[j].update();
      }
    }

    const last = this.layers[this.layers.length - 1];
    const outputs = new Array(last.length);
    for (let i = 0; i < last.length; i++) {
      outputs[i] = last[i].activationOutput;
    }
    return outputs;
  }
}

// Builds the runtime network from a serialized genome -- the table produced by
// _Genome:serialize() in qpd/ann_neat.lua, as JSON.
export function buildNetwork(genomeData) {
  if (!genomeData || !Array.isArray(genomeData.neurons) || !Array.isArray(genomeData.links)) {
    throw new Error("buildNetwork: genome needs neurons[] and links[]");
  }

  // Layers are the sorted unique x values (Lua: _Genome:_init_unique_layers,
  // which collects distinct x and table.sort()s them -- ascending numeric).
  const uniqueX = [...new Set(genomeData.neurons.map(n => n.x))].sort((a, b) => a - b);
  const layerIndexByX = new Map(uniqueX.map((x, i) => [x, i]));
  const layers = uniqueX.map(() => []);

  const neuronsById = new Map();
  for (const gene of genomeData.neurons) {
    const neuron = new Neuron(gene);
    if (neuronsById.has(neuron.id)) {
      throw new Error(`buildNetwork: duplicate neuron id ${neuron.id}`);
    }
    neuronsById.set(neuron.id, neuron);
    layers[layerIndexByX.get(gene.x)].push(neuron);
  }

  // Within a layer, order by y (Lua sorts each layer on get_y()).
  //
  // ⚠️ Lua's table.sort is NOT stable and JS's sort IS, so two neurons sharing
  // one (x, y) could be ordered differently by the two ports -- and nothing
  // downstream would announce it. tools/export_genome.lua counts such
  // collisions and reports them; this fixture has none.
  for (const layer of layers) {
    layer.sort((a, b) => a.y - b.y);
  }

  // Links, in genome order, enabled only (Lua: ANN:new skips disabled genes
  // and errors when an endpoint is absent).
  for (const gene of genomeData.links) {
    if (!gene.enabled) continue;
    const inputNeuron = neuronsById.get(gene.input_neuron_id);
    const outputNeuron = neuronsById.get(gene.output_neuron_id);
    if (!inputNeuron || !outputNeuron) {
      throw new Error(`buildNetwork: link ${gene.id} references a neuron absent from this genome (${gene.input_neuron_id} -> ${gene.output_neuron_id})`);
    }
    const link = {
      id: gene.id,
      weight: gene.weight,
      recurrent: !!gene.recurrent,
      inputNeuron,
      outputNeuron,
    };
    inputNeuron.outputLinks.push(link);
    outputNeuron.inputLinks.push(link);
  }

  return new Network(layers, neuronsById);
}
